# frozen_string_literal: true

require "json"
require "securerandom"

# Elasticsearchの応答またはRubyクライアントの例外を記録する。
def check_search(client, index_name, body, label)
    puts "\n--- #{label} ---"
    response = client.search(index: index_name, body: body)
    puts "HTTP status: #{response.status}"
    data = response.body
    puts JSON.pretty_generate(data.reject { |key, _| key == "hits" })
    hits = data.dig("hits", "hits") || []
    puts "hits: #{hits.length}, highlighted hits: #{hits.count { |hit| hit.key?("highlight") }}"
    return :failed if data.dig("_shards", "failed").to_i > 0
    return :no_hits if hits.empty?
    return :no_highlight if body.key?(:highlight) && hits.none? { |hit| hit.key?("highlight") }

    :ok
rescue StandardError => error
    puts "Exception: #{error.class}"
    puts error.message
    puts "HTTP status: #{error.status}" if error.respond_to?(:status)
    if error.respond_to?(:response)
        response = error.response
        puts "Response: #{response.inspect}" if response.nil? == false
    end
    :failed
end

abort "development環境でのみ実行できます" if Rails.env.development? == false
abort "独立した開発クラスタであることを確認し CHECK_HIGHLIGHT=1 を指定してください" if ENV["CHECK_HIGHLIGHT"] != "1"

client = AreSearch.client
info = client.info.body
puts "Elasticsearch: #{info.dig('version', 'number')} / cluster: #{info['cluster_name']}"

setting_key = "indices.breaker.request.limit"
settings = client.cluster.get_settings(flat_settings: true, include_defaults: true).body
original_limit = settings.fetch("transient", {})[setting_key]
puts "Original transient: #{original_limit.inspect}"
puts "Original persistent: #{settings.fetch('persistent', {})[setting_key].inspect}"
puts "Default: #{settings.fetch('defaults', {})[setting_key].inspect}"

index_name = "check_highlight_#{SecureRandom.hex(8)}"
index_created = false
restore_needed = false
reproduced = false

begin
    # 既存のindexやDBを変更せず、長いstore済み本文を持つ試験専用indexを作る。
    client.indices.create(index: index_name, body: {
        settings: { number_of_shards: 1, number_of_replicas: 0 },
        mappings: { _source: { enabled: false }, properties: { body: { type: "text", store: true } } },
    })
    index_created = true
    25.times do |i|
        client.index(index: index_name, id: i.to_s, refresh: true, body: { body: "highlighttoken example text. " * 10000 })
    end
    body = { query: { match: { body: "highlighttoken" } }, size: 25, _source: false }
    highlight_body = body.merge(highlight: {
        type: "unified", fields: { body: { fragment_size: 200, number_of_fragments: 3 } },
    })

    abort "通常設定でハイライト検索に成功しませんでした" if check_search(client, index_name, highlight_body, "baseline") != :ok

    # 上限を段階的に下げ、同一条件のハイライトなし検索と比較する。
    ["1mb", "256kb", "64kb", "16kb", "4kb", "1kb"].each do |limit|
        restore_needed = true
        client.cluster.put_settings(body: { transient: { setting_key => limit } })
        plain_result = check_search(client, index_name, body, "#{limit}: without highlight")
        highlight_result = check_search(client, index_name, highlight_body, "#{limit}: with highlight")

        if plain_result == :ok && highlight_result == :failed
            reproduced = true
            puts "\nハイライトありの場合だけ検索が失敗しました。上記エラーを確認してください。"
            break
        end
        break if plain_result != :ok
    end
ensure
    # 設定の復元を最優先し、元のtransient値がなければnullに戻す。
    begin
        if restore_needed
            client.cluster.put_settings(body: { transient: { setting_key => original_limit } })
            restored = client.cluster.get_settings(flat_settings: true).body.fetch("transient", {})[setting_key]
            raise "設定の復元確認に失敗しました: #{restored.inspect}" if restored != original_limit
            puts "\nRestored transient: #{restored.inspect}"
        end
    ensure
        if index_created
            client.indices.delete(index: index_name)
            puts "Deleted test index: #{index_name}"
        end
    end
end

puts "ハイライトありの場合だけ失敗する条件を再現できませんでした。" if reproduced == false

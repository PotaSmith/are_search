# frozen_string_literal: true

module AreSearch
    class PaginatedCollection < Array

        # ページネーション結果コレクション

        # Kaminari paginate / 前後ページ系 helper の使用を想定
        attr_reader :page, :per_page, :pagination_total_count
        alias current_page page # Kaminari will_paginate 互換
        alias limit_value per_page # Kaminari paginate / page_entries_info 互換

        attr_reader :total_count # Kaminari page_entries_info の使用を想定
        alias total_entries total_count # will_paginate 互換

        # 検索結果から計算済みのページング用件数を受け取り、レコードのページング情報だけを保持する。
        def initialize(
            records,
            page:,
            per_page:,
            total_count:,
            pagination_total_count:
        )
            raise ArgumentError, "per_page は1以上で指定してください" if per_page.to_i < 1
            super(records)

            @page = page.to_i
            @per_page = per_page.to_i
            @total_count = total_count.to_i
            @pagination_total_count = pagination_total_count.to_i
        end

        def dup
            PaginatedCollection.new(
                to_a.dup,
                page:                   @page,
                per_page:               @per_page,
                total_count:            @total_count,
                pagination_total_count: @pagination_total_count,
            )
        end

        #
        # page, per_page は検索パラメータそのまま
        # 検索パラメータチェックにより数値保証はある
        # page 省略時は 1
        # per_page 省略時は 25
        #

        # Kaminari paginate / page_entries_info の使用を想定
        def total_pages
            return 0 if @pagination_total_count == 0

            (@pagination_total_count.to_f / @per_page).ceil
        end

        def first_page?
            @page <= 1
        end

        def last_page?
            @page == total_pages
        end

        # will_paginate互換
        def out_of_range?
            @page < 1 || @page > total_pages
        end
        alias out_of_bounds? out_of_range? # will_paginate互換

        # Kaminari 前後ページ系 helper の使用を想定
        def previous_page
            return nil if first_page?

            @page - 1
        end
        alias prev_page previous_page # Kaminari 前ページ系 helper 互換

        # Kaminari 次ページ系 helper の使用を想定
        def next_page
            return nil if last_page?
            return nil if out_of_range?

            @page + 1
        end

        # Kaminari page_entries_info の使用を想定
        def offset
            (@page - 1) * @per_page
        end
        alias offset_value offset # Kaminari page_entries_info 互換

        # Kaminari page_entries_info の使用を想定
        def entry_name(count:)
            "entry"
        end

    end

    class SearchResult

        # 検索結果オブジェクト
        #
        # records_with_hit
        #   ActiveRecord のレコードと、対応する Elasticsearch の
        #   _index, _id, _source、fields、highlight、index_target_name 等の情報を検索順で返す。
        #   フィールド名は Symbolで、先頭の "_" は削除し index, source, fields, highlightのように変更。
        #   _source、fields、highlightは対象 hit に値が無い場合は空 Hash。
        #
        # aggs(name = nil)
        #   集計名を指定した場合は、key_as_string を優先した簡易集計結果を返す。
        #   key がある bucket は [key, doc_count]、key がない bucket は doc_count。
        #   対象 aggregation が無い場合は []。
        #   集計名を省略した場合は、key を使った簡易集計結果全体を返す。
        #
        # status
        #   検索の終了状態を返す。
        #   :ok は検索実行済み、:params_invalid と :search_fail は検索未実行。

        STATUS_OK              = :ok
        STATUS_PARAMS_INVALID  = :params_invalid
        STATUS_SEARCH_FAIL     = :search_fail

        STATUSES = [
            STATUS_OK,
            STATUS_PARAMS_INVALID,
            STATUS_SEARCH_FAIL,
        ].freeze

        attr_reader :status,
            :records,
            :records_with_hit,
            :raw_response,
            :total_count,
            :es_total_count,
            :hits_count,
            :max_result_window,
            :pagination_total_count

        # 検索結果の件数情報を組み立て、recordsをページネーション用コレクションへ変換する。
        def initialize(
            records,
            records_with_hit,
            page:,
            per_page:,
            es_total_count:,
            hits_count:,
            max_result_window:,
            raw_response: nil,
            status: STATUS_OK,
            highlight_omitted: false
        )
            if STATUSES.include?(status) == false
                raise ArgumentError, "未知の検索結果statusです: #{status.inspect}"
            end

            @status = status
            @records_with_hit = records_with_hit
            @raw_response = raw_response
            @highlight_omitted = highlight_omitted

            # これ以降が計算

            @es_total_count = es_total_count.to_i
            @hits_count = hits_count.to_i
            @max_result_window = max_result_window.to_i

            # 補正値
            dropped_count = @hits_count - records.size

            # 補正込の es内データ件数
            @total_count = @es_total_count - dropped_count

            # 補正込の esが検索結果として返却した総数
            @pagination_total_count = [@es_total_count, @max_result_window].min - dropped_count

            @records = PaginatedCollection.new(
                records,
                page:                   page,
                per_page:               per_page,
                total_count:            @total_count,
                pagination_total_count: @pagination_total_count,
            )

            # aggs
            @aggs = {}
            @str_key_aggs = {}
            build_aggs_results

            @suggest = {}
            @suggest_words = {}
            build_suggest_results
        end

        # request circuit breaker によりhighlightを除いて再検索した結果か返す。
        def highlight_omitted?
            @highlight_omitted
        end

        # 集計名を指定した場合は表示用キーの簡易結果を返し、省略時は内部キーの全体を返す。
        def aggs(name = nil)
            return @aggs if name.nil?

            @str_key_aggs.fetch(name.to_sym, [])
        end

        # suggest名を指定し、入力tokenごとの候補文字列を返す。
        def suggest(name = nil)
            return @suggest if name.nil?

            @suggest_words.fetch(name.to_sym, [])
        end

        def over_max_result_window?
            @es_total_count > @max_result_window && (@records.offset + @hits_count) >= @max_result_window
        end

        private

        #########################################################################
        # 簡易アクセスsuggest生成
        #########################################################################

        # optionのtextの中身だけを抽出する
        def build_suggest_results
            return if @raw_response.nil?
            suggest = @raw_response["suggest"]

            return if suggest.nil?

            suggest.each do |suggest_name, suggest_results|
                sub_results = {}
                sub_result_words = {}
                suggest_results.each do |suggest_result|
                    sub_results[suggest_result["text"]] = suggest_result["options"]

                    option_text = []
                    suggest_result["options"].each do |option|
                        option_text << option["text"]
                    end
                    sub_result_words[suggest_result["text"]] = option_text
                end

                @suggest[suggest_name.to_sym] = sub_results
                @suggest_words[suggest_name.to_sym] = sub_result_words
            end
        end

        #########################################################################
        # 簡易アクセスaggs生成
        #########################################################################

        # buckets 無しと、Hash/Array形式のbucketを、内部キー用と表示用の簡易結果へ変換する。
        # keyがないbucketはdoc_countだけを結果へ追加する。
        def build_aggs_results
            return if @raw_response.nil?
            aggregations = @raw_response["aggregations"]

            return if aggregations.nil?

            aggregations.each do |name, agg|

                # buckets 無しの場合
                if agg.key?("doc_count")
                    agg_result = [agg["doc_count"]]
                    str_key_agg_result = [agg["doc_count"]]

                    name_key = name.to_sym
                    @aggs[name_key] = agg_result
                    @str_key_aggs[name_key] = str_key_agg_result
                    next
                end

                # buckets ありの場合
                if agg.key?("buckets")
                    buckets = agg["buckets"]

                    if buckets.instance_of?(Hash)
                        agg_result = []
                        str_key_agg_result = []

                        buckets.each do |key_name, bucket|
                            # Hashのkeyをbucketのkeyとして使用
                            doc_count = bucket["doc_count"]
                            agg_result << [key_name, doc_count]
                            str_key_agg_result << [key_name, doc_count]
                        end

                        name_key = name.to_sym
                        @aggs[name_key] = agg_result
                        @str_key_aggs[name_key] = str_key_agg_result
                        next
                    end

                    if buckets.instance_of?(Array)
                        agg_result = []
                        str_key_agg_result = []

                        buckets.each do |bucket|
                            if bucket.key?("key")
                                # keyがある通常のbucket
                                key = bucket["key"]
                                str_key = key

                                if bucket.key?("key_as_string")
                                    str_key = bucket["key_as_string"]
                                end

                                doc_count = bucket["doc_count"]
                                agg_result << [key, doc_count]
                                str_key_agg_result << [str_key, doc_count]
                            else
                                # keyがないbucket
                                doc_count = bucket["doc_count"]
                                agg_result << doc_count
                                str_key_agg_result << doc_count
                            end
                        end

                        name_key = name.to_sym
                        @aggs[name_key] = agg_result
                        @str_key_aggs[name_key] = str_key_agg_result
                        next
                    end
                end
            end
        end
    end
end

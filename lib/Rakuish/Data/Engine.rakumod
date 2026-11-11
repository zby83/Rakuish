use Rakuish::Data::Table;
use Rakuish::Data::Cursor;
use Rakuish::Result;

unit role Rakuish::Data::Engine;

# Rakuish::Data::Engine —— 数据引擎契约（DuckDB / SQLite 适配器实现）。
# 上层只依赖这个角色 + Table/Cursor；不直接依赖某个数据库驱动。
#
# :max-rows 是 0.64 的大结果保护：引擎在物化前把 LIMIT 下推进 SQL，
# 避免 `select *` 一次性把全部行读进内存。不传时行为与旧版完全一致。
# 0.67 的 cursor() 则是真正的惰性执行：只在被拉取时向驱动要下一批行。

method query(Str $sql, *@params, Int :$max-rows --> Rakuish::Data::Table) { ... }
method execute(Str $sql, *@params --> Int) { ... }
method begin() { ... }
method commit() { ... }
method rollback() { ... }
method tables(--> Rakuish::Data::Table) { ... }
method schema(Str $table --> Rakuish::Data::Table) { ... }
method close(--> Nil) { ... }

# 流式游标是可选能力：给默认「明确拒绝」实现，而不是 stub。
# 不支持的引擎不能静默退化成 query() 一次性物化，否则「惰性」就是假承诺。
method cursor(Str $sql, *@params, Int :$batch-size = 1000,
              Int :$max-rows --> Rakuish::Data::Cursor) {
    X::Rakuish::Unsupported.new(
        :detail('当前引擎不支持流式游标；请用 DuckDB/SQLite 引擎的 cursor() 或 query()')
    ).throw
}

# 外部文件读写只有 DuckDB 实现；其它引擎给出明确「不支持」而不是静默按文本处理。
# $path 必须是**调用方经 Sys.resolve 校验过的绝对路径**：引擎自身不碰 Sys，
# 也不替 Agent 开放外部访问（V-130 / V-152 / V-160）。
method read-parquet(Str $path, Int :$max-rows --> Rakuish::Data::Table) {
    X::Rakuish::Unsupported.new(
        :detail('当前引擎不支持 Parquet 读取；请用 DuckDB 引擎')
    ).throw
}

method write-parquet(Str $path, Str $sql --> Int) {
    X::Rakuish::Unsupported.new(
        :detail('当前引擎不支持 Parquet 写入；请用 DuckDB 引擎')
    ).throw
}

method read-csv(Str $path, Int :$max-rows --> Rakuish::Data::Table) {
    X::Rakuish::Unsupported.new(
        :detail('当前引擎不支持 CSV 外部读取；请用 DuckDB 引擎')
    ).throw
}

method write-csv(Str $path, Str $sql --> Int) {
    X::Rakuish::Unsupported.new(
        :detail('当前引擎不支持 CSV 外部写入；请用 DuckDB 引擎')
    ).throw
}

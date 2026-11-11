use Rakuish::Data::Table;

unit role Rakuish::Data::Engine;

# Rakuish::Data::Engine —— 数据引擎契约（DuckDB / SQLite 适配器实现）。
# 上层只依赖这个角色 + Table；不直接依赖某个数据库驱动。

method query(Str $sql, *@params --> Rakuish::Data::Table) { ... }
method execute(Str $sql, *@params --> Int) { ... }
method begin() { ... }
method commit() { ... }
method rollback() { ... }
method tables(--> Rakuish::Data::Table) { ... }
method schema(Str $table --> Rakuish::Data::Table) { ... }
method close(--> Nil) { ... }

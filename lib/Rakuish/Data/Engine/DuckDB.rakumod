use Rakuish::Data::Engine;
use Rakuish::Data::Table;
use Rakuish::Result;

unit class Rakuish::Data::Engine::DuckDB does Rakuish::Data::Engine;

# DuckDB 适配器：默认只读、禁止外部文件访问；DB::DuckDB 是运行时可选依赖。
#
# 不在这里 `use DB::DuckDB`：核心 rakuish 安装不应被 DuckDB 的 NativeCall
# 库拖住。第一次 new 时才 require；缺失时给出明确安装提示。

has Str  $.path = ':memory:';
has Bool $.read-only = True;
has Bool $.safe = True;
has Int  $.threads;
has Str  $.memory-limit;
has Int  $.max-execution-time-ms = 0;
has      $!db;

submethod TWEAK() {
    my $mod = try { require ::('DB::DuckDB') };
    my Bool $loaded = try { $mod.^name eq 'DB::DuckDB' } // False;
    X::Rakuish::Unsupported.new(
        :detail('DuckDB 引擎未安装；请先 zef install DB::DuckDB（它依赖 Alien::Libduckdb）')
    ).throw unless $loaded;

    my %opts;
    # DuckDB 的外部访问是绕过 Sys root 的主要入口；默认关闭。
    %opts<enable_external_access> = 'false' if $!safe;
    %opts<max_execution_time> = $!max-execution-time-ms
        if $!max-execution-time-ms > 0;

    $!db = $mod.new(
        :$!path,
        :$!threads,
        :$!memory-limit,
        :session-options(%opts),
    );
}

method !read-query(Str $sql --> Bool) {
    my Str $s = $sql.trim.lc;
    return False if $s ~~ /<?wb>(insert|update|delete|copy|create|drop|alter|attach|detach|install|load)<?wb>/;
    so $s ~~ /^ (select|with|show|describe|pragma|explain|values)<?wb>/;
}

method query(Str $sql, *@params, Int :$max-rows --> Rakuish::Data::Table) {
    CATCH { default {
        .throw if $_ ~~ X::Rakuish::V3;   # 自己的异常族原样抛（只读 / 沙箱 / 限制）
        X::Rakuish::Data.new(
            :detail('DuckDB query 失败: ' ~ .message.chomp)
        ).throw;
    } }
    X::Rakuish::Unsupported.new(
        :detail('只读 DuckDB 引擎只允许 SELECT/SHOW/DESCRIBE/EXPLAIN')
    ).throw if $!read-only && !self!read-query($sql);

    # LIMIT 下推：在物化之前截断，不让大结果一次进内存。
    my Str $stmt = $sql;
    my @args = @params;
    if $max-rows.defined && $max-rows >= 0 {
        $stmt = "select * from ($sql) as __rakuish_limited limit ?";
        @args.push($max-rows);
    }
    my $res = $!db.query($stmt, |@args);
    my @columns = $res.keys.List;
    my @rows = $res.hashes.List;
    Rakuish::Data::Table.new(:columns(@columns), :rows(@rows));
}

method execute(Str $sql, *@params --> Int) {
    CATCH { default {
        .throw if $_ ~~ X::Rakuish::V3;
        X::Rakuish::Data.new(
            :detail('DuckDB execute 失败: ' ~ .message.chomp)
        ).throw;
    } }
    X::Rakuish::Unsupported.new(
        :detail('只读 DuckDB 引擎不允许 execute；请用 :!read-only 新建引擎')
    ).throw if $!read-only;
    $!db.execute($sql, |@params);
}

method begin() {
    X::Rakuish::Unsupported.new(
        :detail('只读 DuckDB 引擎不允许事务')
    ).throw if $!read-only;
    $!db.session.begin;
}

method commit() {
    X::Rakuish::Unsupported.new(
        :detail('只读 DuckDB 引擎不允许事务')
    ).throw if $!read-only;
    $!db.session.commit;
}

method rollback() {
    X::Rakuish::Unsupported.new(
        :detail('只读 DuckDB 引擎不允许事务')
    ).throw if $!read-only;
    $!db.session.rollback;
}

method tables(--> Rakuish::Data::Table) {
    self.query('show tables');
}

method schema(Str $table --> Rakuish::Data::Table) {
    my Str $safe-name = $table.subst('"', '""', :g);
    self.query(qq{DESCRIBE SELECT * FROM "$safe-name"});
}

method close(--> Nil) {
    $!db.close if $!db.defined;
    $!db = Nil;
}

# ── Parquet（0.64）───────────────────────────────────────────────────
# 只有显式 :!safe 才允许 DuckDB 触碰文件；$path 必须是调用方经 Sys.resolve
# 校验过的绝对路径（引擎自身不碰 Sys，也不替 Agent 开放外部访问）。
method read-parquet(Str $path, Int :$max-rows --> Rakuish::Data::Table) {
    CATCH { default {
        .throw if $_ ~~ X::Rakuish::V3;
        X::Rakuish::Data.new(:detail('Parquet 读取失败: ' ~ .message.chomp)).throw;
    } }
    X::Rakuish::Unsupported.new(
        :detail('Parquet 读取需要显式允许外部访问（:!safe / open-data :allow-external）')
    ).throw if $!safe;
    X::Rakuish::Sandbox.new(:detail('Parquet 路径不能为空')).throw unless $path.chars;
    return self.query('select * from read_parquet(?)', $path)
        unless $max-rows.defined;
    self.query('select * from read_parquet(?)', $path, :max-rows($max-rows))
}

method write-parquet(Str $path, Str $sql --> Int) {
    CATCH { default {
        .throw if $_ ~~ X::Rakuish::V3;
        X::Rakuish::Data.new(:detail('Parquet 导出失败: ' ~ .message.chomp)).throw;
    } }
    X::Rakuish::Unsupported.new(
        :detail('Parquet 写入需要显式允许外部访问（:!safe）')
    ).throw if $!safe;
    X::Rakuish::Unsupported.new(
        :detail('只读 DuckDB 引擎不允许写 Parquet；请用 :!read-only')
    ).throw if $!read-only;
    X::Rakuish::Data.new(
        :detail('Parquet 导出 SQL 不允许包含分号')
    ).throw if $sql.contains(';');
    my Str $esc = $path.subst("'", "''", :g);
    $!db.execute("COPY ($sql) TO '$esc' (FORMAT PARQUET)");
    0
}

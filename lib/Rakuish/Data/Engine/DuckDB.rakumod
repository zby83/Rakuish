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

method query(Str $sql, *@params --> Rakuish::Data::Table) {
    X::Rakuish::Unsupported.new(
        :detail('只读 DuckDB 引擎只允许 SELECT/SHOW/DESCRIBE/EXPLAIN')
    ).throw if $!read-only && !self!read-query($sql);
    my $res = $!db.query($sql, |@params);
    my @columns = $res.keys.List;
    my @rows = $res.hashes.List;
    Rakuish::Data::Table.new(:columns(@columns), :rows(@rows));
}

method execute(Str $sql, *@params --> Int) {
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

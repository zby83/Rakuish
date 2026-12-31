use JSON::Fast;
use nqp;

# Rakuish dev Installation site 构建工具（1.57.0 / ADR-0111）
#
# 用法： raku tools/rakuish-devsite.raku [<root>]
#
# 把 <root>/lib 下的 .rakumod 按 Rakuish 一个 dist 装进 <root>/lib/.rakuish-site
# （Installation 仓库布局：dist/ short/ sources/ precomp/）。bin/rakuish 在
# manifest 校验通过时直接注册这个 Installation 仓库，跳过 Rakudo FileSystem
# 仓库每次进程的全文 id 哈希（~300ms，RT#129776）。
#
# 重建只清 dist/ short/ sources/，**保留 precomp/**：源码改动后只有内容 checksum
# 变了的模块会被 Rakudo 重新预编译。manifest.txt 记录平台、所有 .rakumod 与目录的
# size/mtime 以及 META6.json 的 sha1，供 bin/rakuish 做 ~7ms 快速校验。
# 1.58.0：manifest 带平台标记（windows / linux / macos…）——同一检出在 Windows
# 与 WSL/Linux 间共用时，另一平台的绝对路径不能让启动直接抛 stat 异常。

my $root = (@*ARGS[0] // $*CWD.Str).IO;
my $lib  = $root.add('lib');
my $site = $lib.add('.rakuish-site');
my $meta-f = $root.add('META6.json');
die "找不到 {$meta-f}\n" unless $meta-f.e;
my %meta = from-json($meta-f.slurp);

my Str $name = %meta<name>.Str;
my Str $ver  = (%meta<version> // '0').Str;
my Str $auth = (%meta<auth> // '').Str;
my Str $api  = (%meta<api> // '0').Str;
my Str $dist-id = nqp::sha1($name ~ "\0" ~ $ver ~ "\0" ~ $auth ~ "\0" ~ $api);

my sub rm-tree(IO::Path $d) {
    return unless $d.e;
    for $d.dir -> $e {
        if $e.d { rm-tree($e) }
        else { try { $e.unlink } }
    }
    try { $d.rmdir };
}
for <dist short sources> -> $d {
    if $site.add($d).e { rm-tree($site.add($d)) }
}
for <dist short sources precomp bin resources> -> $d {
    $site.add($d).mkdir unless $site.add($d).e;
}

my %provides;
for %meta<provides>.kv -> $mod, $path {
    next unless $path ~~ Str;
    my Str $rel = $path.subst(/^ 'lib/' /, '');
    my $f = $lib.add($rel);
    next unless $f.e;
    my Str $file-id = nqp::sha1($mod ~ $dist-id);
    my $content = $f.slurp(:bin);
    $site.add('sources').add($file-id).spurt($content);
    %provides{$mod} = $path => {
        :file($file-id),
        :time($f.modified.Num),
    };
    my Str $sum = nqp::sha1(nqp::join("\n", nqp::split("\r\n",
        $content.decode('iso-8859-1'))));
    my $sd = $site.add('short').add(nqp::sha1($mod));
    $sd.mkdir unless $sd.e;
    $sd.add($dist-id).spurt("$ver\n$auth\n$api\n$file-id\n$sum\n");
}
%meta<provides> = %provides;
$site.add('dist').add($dist-id).spurt(to-json(%meta, :sorted-keys));
$site.add('version').spurt('2');

# manifest：所有 .rakumod + 所有目录的 size/mtime（bin/rakuish 启动时 nqp::stat 比对）
my @files; my @dirs;
my sub walk(IO::Path $d) {
    @dirs.push($d.Str);
    for $d.dir -> $e {
        next if $e.basename.starts-with('.');
        if $e.d { walk($e) }
        elsif $e.extension eq 'rakumod' { @files.push($e.Str) }
    }
}
walk($lib);
my Str $m = '';
for @files.sort -> $f {
    $m ~= 'F ' ~ $f ~ ' ' ~ nqp::stat($f, nqp::const::STAT_FILESIZE)
         ~ ' ' ~ nqp::stat($f, nqp::const::STAT_MODIFYTIME) ~ "\n";
}
for @dirs.sort -> $d {
    $m ~= 'D ' ~ $d ~ ' ' ~ nqp::stat($d, nqp::const::STAT_MODIFYTIME) ~ "\n";
}
my Str $meta-digest = nqp::sha1($meta-f.slurp);
my Str $plat = $*DISTRO.is-win ?? 'windows' !! $*DISTRO.name;
$site.add('manifest.txt').spurt("PLAT $plat\nMETA $meta-digest\n$m");

my $count = %provides.elems;
note "rakuish devsite: built $count modules (dist $dist-id)";

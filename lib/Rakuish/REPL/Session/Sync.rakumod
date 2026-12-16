# Rakuish 侧 `sync` 命令（1.23.0 / ADR-0088 / V-413）。
#
# 只做控制面：status / init / push / pull / snapshot / compact。
# 业务写入仍走 Rakuish::Sync::Journal；本命令负责开本地 store、连中继、
# 推进游标。DB::SQLite 是运行时可选依赖，缺失时由 Store 抛 Unsupported。
#
# 功能包 `sync` 默认关闭，由 !dispatch-command 统一拦截。
unit role Rakuish::REPL::Session::Sync;

use JSON::Fast;
use Rakuish::Result;
# 1.33.1 / Phase 2：同步子系统（Sync::Store/Journal/Merge/Snapshot/Relay + Clock）
# 只在 sync 命令里用 —— 删顶层 use，入口 !cmd-sync 内 require。`-e` 不再为
# 这棵子树买单；X::Rakuish::Sync 在 Rakuish::Result 里（仍 use）。
my constant USAGE =
    '用法: sync <子命令> [选项]' ~
    "\n  status              本地游标 / 中继配置" ~
    "\n  init ORIGIN         绑定本设备名（写入 sync.origin / sync.db）" ~
    "\n  push                把未推送的本地 op 推到中继" ~
    "\n  pull                拉取其他 origin 的 op 并合并" ~
    "\n  snapshot            采集本地快照（--out FILE 可落盘）" ~
    "\n  compact             上传快照并截断中继段" ~
    "\n  选项: --db PATH · --relay URL · --from ORIGIN · --table T" ~
    "\n        --out FILE · --upto SEQ";

method !cmd-sync(Str $raw --> Result) {
    my @argv = $.parse.split-argv($raw.trim).map(*.Str).List;
    @argv.shift if @argv.elems && @argv[0] eq 'sync';

    my Str $sub = '';
    my Str $arg = '';
    my Bool $have-sub = False;
    my %opt;
    my @tables;
    my Int $i = 0;
    while $i < @argv.elems {
        my Str $a = @argv[$i];
        return Result.new(:ok, :op<sync>, :out(USAGE))
            if $a eq '--help' || $a eq '-h';
        if $a ~~ /^ '--' (.+) $/ {
            my Str $key = ~$0;
            my Str $val = $i + 1 < @argv.elems ?? @argv[$i + 1] !! '';
            $i += 2;
            return Result.new(:!ok, :code(2), :op<sync>,
                :err("选项 --{$key} 缺少值\n{USAGE}")) unless $val.chars;
            if $key eq 'table' { @tables.push($val) }
            else { %opt{$key} = $val }
            next;
        }
        if !$have-sub { $sub = $a; $have-sub = True }
        elsif !$arg.chars { $arg = $a }
        else {
            return Result.new(:!ok, :code(2), :op<sync>,
                :err("无法识别的参数: {$a}\n{USAGE}"));
        }
        $i++;
    }
    $sub = 'status' unless $sub.chars;

    my Result $res;
    {
        CATCH {
            when X::Rakuish::V3 {
                $res = Result.new(:!ok, :code(1), :op<sync>, :err(.message));
            }
            default {
                $res = Result.new(:!ok, :code(1), :op<sync>,
                    :err('sync 失败: ' ~ .message.chomp));
            }
        }
        $res = do given $sub {
            when 'status'   { self!sync-status(%opt) }
            when 'init'     { self!sync-init($arg, %opt) }
            when 'push'     { self!sync-push(%opt) }
            when 'pull'     { self!sync-pull(%opt) }
            when 'snapshot' { self!sync-snapshot(%opt, @tables) }
            when 'compact'  { self!sync-compact(%opt, @tables) }
            when 'help'     { Result.new(:ok, :op<sync>, :out(USAGE)) }
            default {
                Result.new(:!ok, :code(2), :op<sync>,
                    :err("未知子命令: {$sub}\n{USAGE}"));
            }
        };
    }
    self!mark-recorded;
    $res;
}

method !sync-db(%opt --> Str) {
    my Str $db = (%opt<db> // %.config{'sync.db'} // '').Str;
    $db.chars ?? $db !! $.sys.cwd.add('.rakuish-sync.db').Str;
}

method !sync-relay(%opt --> Str) {
    (%opt<relay> // %.config{'sync.relay'} // '').Str;
}

method !sync-store(%opt --> Any) {
    require Rakuish::Sync::Store;
    ::("Rakuish::Sync::Store").new(:path(self!sync-db(%opt)));
}

method !sync-relay-client(%opt --> Any) {
    require Rakuish::Sync::Relay;
    my Str $url = self!sync-relay(%opt);
    X::Rakuish::Sync.new(
        :kind<relay>,
        :detail('未配置中继地址：用 --relay URL 或 config set sync.relay URL')
    ).throw unless $url.chars;
    ::("Rakuish::Sync::Relay").new(:url($url));
}

method !sync-status(%opt --> Result) {
    require Rakuish::Sync::Journal;
    my Str $db = self!sync-db(%opt);
    my Str $url = self!sync-relay(%opt);
    my $store = self!sync-store(%opt);
    LEAVE { try $store.close }

    my Str $origin = $store.origin;
    my Int $pending = 0;
    if $origin.chars {
        my $journal = ::("Rakuish::Sync::Journal").new(:$store);
        $pending = $journal.pending.elems;
    }
    my @peers = $store.rows(
        'select origin, last_seq from _peer_cursor order by origin'
    ).map({ "{$_<origin>}={$_<last_seq>}" }).List;

    my @lines =
        "db={$db}",
        "origin=" ~ ($origin.chars ?? $origin !! '(未绑定，先 sync init NAME)'),
        'relay=' ~ ($url.chars ?? $url !! '(未配置)'),
        "local-seq={$store.last-local-seq}"
            ~ " pushed={$store.last-pushed-seq} pending={$pending}",
        'peers=' ~ (@peers.elems ?? @peers.join(' ') !! '-');

    Result.new(:ok, :op<sync>, :out(@lines.join("\n")),
        :value(%(
            origin  => $origin,
            db      => $db,
            relay   => $url,
            local   => $store.last-local-seq,
            pushed  => $store.last-pushed-seq,
            pending => $pending,
        )));
}

method !sync-init(Str $arg, %opt --> Result) {
    my Str $origin = $arg.trim;
    X::Rakuish::Sync.new(
        :kind<store>, :detail("用法: sync init ORIGIN\n{USAGE}")
    ).throw unless $origin.chars;

    my Str $db = self!sync-db(%opt);
    my $store = self!sync-store(%opt);
    LEAVE { try $store.close }
    $store.set-origin($origin);

    %.config{'sync.origin'} = $origin;
    %.config{'sync.db'} = $db;
    %.config{'sync.relay'} = %opt<relay>.Str
        if (%opt<relay> // '').Str.chars;
    self!save-config;

    Result.new(:ok, :op<sync>,
        :out("已绑定设备名 {$origin}（库 {$db}）"), :value($origin));
}

method !sync-push(%opt --> Result) {
    require Rakuish::Sync::Journal;
    my $store = self!sync-store(%opt);
    LEAVE { try $store.close }
    my Str $origin = $store.origin;
    X::Rakuish::Sync.new(
        :kind<store>, :detail('本地库未绑定设备名：先 sync init NAME')
    ).throw unless $origin.chars;

    my $journal = ::("Rakuish::Sync::Journal").new(:$store);
    my @ops = $journal.pending;
    unless @ops.elems {
        return Result.new(:ok, :op<sync>,
            :out("没有待推送的 op（origin={$origin}）"), :value(0));
    }

    my $relay = self!sync-relay-client(%opt);
    my %res = $relay.push($origin, @ops);
    my Int $upto = @ops.map({ .<seq>.Int }).max;
    my Int $marked = $journal.mark-applied($upto);

    Result.new(:ok, :op<sync>,
        :out("推送 {$origin} 的 {@ops.elems} 条 op，确认到 seq={$upto}"
            ~ "（标记 {$marked} 条）"),
        :value(%( pushed => @ops.elems, upto => $upto,
                  marked => $marked, relay => %res )));
}

method !sync-pull(%opt --> Result) {
    require Rakuish::Sync::Merge;
    my $store = self!sync-store(%opt);
    LEAVE { try $store.close }
    my Str $origin = $store.origin;
    X::Rakuish::Sync.new(
        :kind<store>, :detail('本地库未绑定设备名：先 sync init NAME')
    ).throw unless $origin.chars;

    my $relay = self!sync-relay-client(%opt);
    my Str $only = (%opt<from> // '').Str;
    my @peers = $relay.origins.map({ .<origin>.Str }).grep(* ne $origin);
    @peers = @peers.grep(* eq $only) if $only.chars;
    unless @peers.elems {
        return Result.new(:ok, :op<sync>, :out('没有可拉取的其他 origin'),
            :value(%( peers => 0, applied => 0 )));
    }

    my $merge = ::("Rakuish::Sync::Merge").new(:$store);
    my Int $applied = 0;
    my Int $seen = 0;
    my @lines;
    for @peers -> $peer {
        my %cur = $store.row(
            'select last_seq from _peer_cursor where origin = ?', $peer
        );
        my Int $after = (%cur<last_seq> // 0).Int;
        my %data = $relay.pull($peer, :$after);
        my @ops = (%data<ops> // ()).List;
        next unless @ops.elems;

        my Int $upto = @ops.map({ .<seq>.Int }).max;
        my %count = $merge.apply(@ops);
        $applied += %count<applied>.Int;
        $seen += @ops.elems;
        $store.execute(
            'insert into _peer_cursor (origin, last_seq) values (?, ?)'
            ~ ' on conflict(origin) do update set'
            ~ ' last_seq = case when last_seq < excluded.last_seq'
            ~ ' then excluded.last_seq else last_seq end',
            $peer, $upto
        );
        @lines.push("{$peer}: {@ops.elems} 条（applied {%count<applied>}"
            ~ " lost {%count<lost>} skipped {%count<skipped>}）→ seq={$upto}");
    }

    @lines.push('没有新的 op') unless @lines.elems;
    Result.new(:ok, :op<sync>, :out(@lines.join("\n")),
        :value(%( peers => @peers.elems, seen => $seen, applied => $applied )));
}

method !sync-snapshot(%opt, @tables --> Result) {
    require Rakuish::Sync::Snapshot;
    my $store = self!sync-store(%opt);
    LEAVE { try $store.close }
    my Str $origin = $store.origin;
    X::Rakuish::Sync.new(
        :kind<store>, :detail('本地库未绑定设备名：先 sync init NAME')
    ).throw unless $origin.chars;

    my $snapshot = ::("Rakuish::Sync::Snapshot").new(:$store);
    my %snap = $snapshot.capture(|@tables);
    my Str $out = '';
    my Str $file = (%opt<out> // '').Str;
    if $file.chars {
        $.sys.write($file, to-json(%snap, :pretty));
        $out = "快照已写入 {$file}";
    }
    else {
        $out = "快照 origin={%snap<origin>} seq={%snap<snapshot_seq>}"
            ~ " rows={%snap<rows>.elems} cursors={%snap<cursors>.elems}";
    }
    Result.new(:ok, :op<sync>, :out($out), :value(%snap));
}

method !sync-compact(%opt, @tables --> Result) {
    require Rakuish::Sync::Snapshot;
    my $store = self!sync-store(%opt);
    LEAVE { try $store.close }
    my Str $origin = $store.origin;
    X::Rakuish::Sync.new(
        :kind<store>, :detail('本地库未绑定设备名：先 sync init NAME')
    ).throw unless $origin.chars;

    my $relay = self!sync-relay-client(%opt);
    my $snapshot = ::("Rakuish::Sync::Snapshot").new(:$store);
    my Int $upto = (%opt<upto> // 0).Int;
    my %snap = $upto > 0
        ?? $snapshot.capture(|@tables, :seq($upto))
        !! $snapshot.capture(|@tables);
    my Int $seq = %snap<snapshot_seq>.Int;

    $relay.put-snapshot($origin, %snap);
    my %res = $relay.compact($origin, $seq);

    Result.new(:ok, :op<sync>,
        :out("已上传快照并截断 {$origin} 到 seq={$seq}"),
        :value(%( snapshot_seq => $seq, compact => %res )));
}

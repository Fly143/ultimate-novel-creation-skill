#!/usr/bin/perl
# ============================================================
# 全能小说作家 - AI味词频率统计（perl 字节级零依赖版）
# 适用：任何 perl 5 核心环境（含缺 Encode/PerlIO 的精简沙箱），
#       不 use utf8、不用 :encoding，纯字节级 UTF-8 处理。
# 用途：写后检测「用词检查」——对照真人实测密度，找出超出人类水平的 AI 味词。
# 分档依据：真人样章每千字实测（高危 0-0.5、中频 0-1.3、正常 0.3-1.0），
#           单类 >1.5/千字 即超出真人水平；高危类真人几乎不用。
#
# 用法:
#   perl wordfreq.byte.pl <正文.txt>                          # 整文件
#   perl wordfreq.byte.pl <正文.txt> --skip-first              # 跳过第一行（标题）
#   perl wordfreq.byte.pl <正文.txt> --stop-at-dashes          # 遇 "----" 行截断（去掉元数据）
#
# 输出: 每类词每千字频次，超档线(>1.5)或高危类(>0.5)标记 ❌，其余按档位显示
# ============================================================
use strict; use warnings;

my $path = shift or do { print STDERR "用法: perl wordfreq.byte.pl <正文.txt> [--skip-first] [--stop-at-dashes]\n"; exit 1 };
my ($skipFirst, $stopDashes) = (0, 0);
for (@ARGV) {
    if ($_ eq "--skip-first") { $skipFirst = 1 }
    elsif ($_ eq "--stop-at-dashes") { $stopDashes = 1 }
    else { print STDERR "❌ 参数错误：未知参数 $_\n"; exit 1 }  # 对齐 py/ps1 rc1（不再静默忽略）
}

# ---- 字节级 UTF-8 序列常量 ----
my $CHAR = qr/[\x00-\x7F]|[\xC2-\xDF][\x80-\xBF]|[\xE0-\xEF][\x80-\xBF]{2}|[\xF0-\xF4][\x80-\xBF]{3}/;
my $WS = qr/(?:[ \t\x0B\x0C\r\n]|\xC2\xA0|\xE3\x80\x80)/;

# ---- 词表（与 references/高级写作技巧-整合版.md 铁律三分档一致）----
# 分档依据：真人样章每千字实测上限——高危类 ≤0.5（然而0.45/不禁0.46/瞬间0.27/宛如0.15/犹如0.38/仿佛0.22），
#           中频类 ≤1.3（微微1.34/淡淡1.34/似乎1.06/不由1.02/心中1.15/轻轻/缓缓/默默/悄悄/眼中/脸上），
#           正常类 0.3-1.0（突然/马上/一下/一些）
# 每行: 档位|词(UTF-8字节)|真人每千字上限
my @WORDSPEC = (
    ["高危", "\xE7\x84\xB6\xE8\x80\x8C", 0.5],      # 然而
    ["高危", "\xE4\xB8\x8D\xE7\xA6\x81", 0.5],      # 不禁
    ["高危", "\xE7\x9E\xAC\xE9\x97\xB4", 0.5],      # 瞬间
    ["高危", "\xE5\xAE\x9B\xE5\xA6\x82", 0.5],      # 宛如
    ["高危", "\xE7\x8A\xB9\xE5\xA6\x82", 0.5],      # 犹如
    ["高危", "\xE4\xBB\xBF\xE4\xBD\x9B", 0.5],      # 仿佛
    ["中频", "\xE5\xBE\xAE\xE5\xBE\xAE", 1.5],      # 微微
    ["中频", "\xE6\xB7\xA1\xE6\xB7\xA1", 1.5],      # 淡淡
    ["中频", "\xE8\xBD\xBB\xE8\xBD\xBB", 1.5],      # 轻轻
    ["中频", "\xE7\xBC\x93\xE7\xBC\x93", 1.5],      # 缓缓
    ["中频", "\xE9\xBB\x98\xE9\xBB\x98", 1.5],      # 默默
    ["中频", "\xE6\x82\x84\xE6\x82\x84", 1.5],      # 悄悄
    ["中频", "\xE5\xBF\x83\xE4\xB8\xAD", 1.5],      # 心中
    ["中频", "\xE7\x9C\xBC\xE4\xB8\xAD", 1.5],      # 眼中
    ["中频", "\xE8\x84\xB8\xE4\xB8\x8A", 1.5],      # 脸上
    ["中频", "\xE4\xBC\xBC\xE4\xB9\x8E", 1.5],      # 似乎
    ["中频", "\xE4\xB8\x8D\xE7\x94\xB1", 1.5],      # 不由
    ["正常", "\xE7\xAA\x81\xE7\x84\xB6", 99],       # 突然
    ["正常", "\xE9\xA9\xAC\xE4\xB8\x8A", 99],       # 马上
    ["正常", "\xE4\xB8\x80\xE4\xB8\x8B", 99],       # 一下
    ["正常", "\xE4\xB8\x80\xE4\xBA\x9B", 99],       # 一些
);

# ---- 读文件（原始字节）----
open(my $fh, "<", $path) or do { print STDERR "无法打开 $path: $!\n"; exit 1 };
binmode($fh);
local $/;
my $t = <$fh>;
close($fh);
$t =~ s/^\xEF\xBB\xBF//;  # 与 fingerprint.byte.pl 同口径：剥 BOM
unless (length($t) > 0) { print STDERR "文件为空\n"; exit 1 }

if ($stopDashes)  { $t =~ s/\r?\n----.*$//s; }
if ($skipFirst)   { $t =~ s/^[^\r\n]*\r?\n//; }

my $total = 0; $total++ while $t =~ /$CHAR/g;
my $totalK = $total/1000.0;
if ($total == 0) { print STDERR "文件为空\n"; exit 1 }  # 对齐同文件 :66（rc1，不再 rc255）

# ---- 统计 ----
my @results;
for my $spec (@WORDSPEC) {
    my ($tier, $word, $cap) = @$spec;
    my $n = 0; $n++ while $t =~ /$word/g;
    my $perK = $n/$totalK;
    my $flag = "";
    $flag = " ❌" if ($cap < 90) && $perK > $cap;  # 按档位 cap 判定；正常类 cap=99 视作不检查（对齐 03_26:230「正常类不检查」与高级写作技巧铁律三分档）
    push @results, { tier=>$tier, word=>$word, perK=>$perK, n=>$n, flag=>$flag };
}

# ---- 连环堆叠检测（★v9.5.7 实测修正）----
# 真人不是不用这些词，是"堆叠"才 AI 味。判定按句长加权 + 部位词降权：
#   堆叠句 = 加权词数 ≥ max(3, 句字符数/15)
# ★v9.5.7 整书修正：按绝对数量报 ⚠️ 在长文上必然误报（9 部真人整书实测 0-24 句/百万字级），
#     改为报告**每万字堆叠句数密度**——密度才是"堆叠是否成问题"的判据：
#     AI 文（2千字 3 句堆叠）≈ 1500 句/万字；真人整书最高（斗破 24 句/657万字）≈ 0.04 句/万字。
#     脚本只报告密度，不标 ⚠️/❌（是否达标由 03_26 4.1c 按文体/章节判定）。
# 注：字节模式下不能用字符类 [。！？] 切句（多字节标点会被拆成单字节误伤），
#     用 CHAR 逐字符消费 + 句末标点字节序列判断句界。
my @WATCH_HI = map { $_->[1] } grep { $_->[0] eq "高危" } @WORDSPEC;   # 权重1
# 中频除身体词外权重1（身体词单独 0.5，避免双重计分）；身体词字节序列显式列出
my @WATCH_MID = map { $_->[1] } grep { $_->[0] eq "中频" } @WORDSPEC;
my @WATCH_BODY = ("\xE5\xBF\x83\xE4\xB8\xAD","\xE7\x9C\xBC\xE4\xB8\xAD","\xE8\x84\xB8\xE4\xB8\x8A"); # 心中/眼中/脸上 权重0.5
# 从 MID 中剔除身体词（字节序列相等比较），避免双重计分
@WATCH_MID = grep { my $w=$_; !grep { $w eq $_ } @WATCH_BODY } @WATCH_MID;
my $stack = 0;
my $stackSample = "";
my ($sbeg, $i) = (0, 0);
my @SENTEND = ("\xE3\x80\x82","\xEF\xBC\x81","\xEF\xBC\x9F","\xE2\x80\xA6","\xEF\xBC\x9B"); # 。！？…；
while ($t =~ /$CHAR/g) {
    my $ch = $&;
    my $isEnd = 0;
    for my $se (@SENTEND) { if ($ch eq $se) { $isEnd = 1; last; } }
    if ($isEnd || ($ch eq "\n") || ($ch eq ";" || $ch eq "!" || $ch eq "?")) {
        my $sent = substr($t, $sbeg, pos($t) - $sbeg - length($ch));
        $sbeg = pos($t);
        my $slen = 0; $slen++ while $sent =~ /$CHAR/g;
        my $score = 0;
        for my $w (@WATCH_HI)  { my $c = 0; $c++ while $sent =~ /$w/g; $score += $c; }
        for my $w (@WATCH_MID) { my $c = 0; $c++ while $sent =~ /$w/g; $score += $c; }
        for my $w (@WATCH_BODY){ my $c = 0; $c++ while $sent =~ /$w/g; $score += 0.5 * $c; }
        my $thresh = $slen / 15;
        $thresh = 3 if $thresh < 3;
        if ($score >= $thresh) {
            $stack++;
            if ($stackSample eq "") {
                $stackSample = $sent;
                $stackSample =~ s/^$WS+|$WS+$//g;
                $stackSample = substr($stackSample, 0, 40) . "…" if length($stackSample) > 40;
            }
        }
    }
}
my $stackPer10k = sprintf("%.2f", 10000.0 * $stack / $total);

# ---- 毒级句式扫描（T1–T6；T1–T3 限额 0，T4–T6 限额 ≤1）----
# 口径与 references/高级写作技巧-整合版.md 铁律五 + 朱雀对策 Gate B 一致：
#   T1 不是A（而）是B（否定铺垫翻转）  T2 不是A更像是/倒像/像是B  T3 那不是X。那是Y
#   T4 与其说A不如说B  T5 ，带着…  T6 他/她知道…
# 引号 “ ” 内对白豁免（角色口语自然否定，不计入；报告侧可标 [需复核]）。
my $BUSHI  = "\xE4\xB8\x8D\xE6\x98\xAF";             # 不是
my $ERSHI  = "\xE8\x80\x8C\xE6\x98\xAF";             # 而是
my $SHI    = "\xE6\x98\xAF";                          # 是
my $GENG   = "\xE6\x9B\xB4\xE5\x83\x8F\xE6\x98\xAF"; # 更像是
my $DAOX   = "\xE5\x80\x92\xE5\x83\x8F";             # 倒像
my $XIANGS = "\xE5\x83\x8F\xE6\x98\xAF";             # 像是
my $NABU   = "\xE9\x82\xA3\xE4\xB8\x8D\xE6\x98\xAF"; # 那不是
my $NA     = "\xE9\x82\xA3\xE6\x98\xAF";             # 那是
my $YQSHUO = "\xE4\xB8\x8E\xE5\x85\xB6\xE8\xAF\xB4"; # 与其说
my $BRSHUO = "\xE4\xB8\x8D\xE5\xA6\x82\xE8\xAF\xB4"; # 不如说
my $DAIZHE = "\xEF\xBC\x8C\xE5\xB8\xA6\xE7\x9D\x80"; # ，带着
my $ZHIDAO = "\xE7\x9F\xA5\xE9\x81\x93";             # 知道
my $TA     = "\xE4\xBB\x96";                          # 他
my $TA2    = "\xE5\xA5\xB9";                          # 她
my $JUHAO  = "\xE3\x80\x82";                          # 。
my $QOPEN  = "\xE2\x80\x9C";                          # “
my $QCLOSE = "\xE2\x80\x9D";                          # ”
my $COMMA  = "\xEF\xBC\x8C";                          # ，

# 引号跨度表（“ … ” 内不计入）
my @QSPAN;
{
    my $p = 0;
    while (1) {
        my $s = index($t, $QOPEN, $p);
        last if $s < 0;
        my $e = index($t, $QCLOSE, $s + length($QOPEN));
        last if $e < 0;
        push @QSPAN, [$s, $e + length($QCLOSE)];
        $p = $e + length($QCLOSE);
    }
}
sub _inq {
    my ($pos) = @_;
    for my $sp (@QSPAN) {
        return 1 if $pos >= $sp->[0] && $pos < $sp->[1];
    }
    return 0;
}
sub _snippet {
    my ($pos, $nchars) = @_;
    my $s = substr($t, $pos, $nchars * 4);
    my $out = "";
    my $c = 0;
    while ($s =~ /$CHAR/g) {
        last if $c++ >= $nchars;
        $out .= $&;
    }
    return $out;
}

my %patN = (T1 => 0, T2 => 0, T3 => 0, T4 => 0, T5 => 0, T6 => 0);
my %patSample;

# T1/T2：从每个「不是」向后看 1–24 字，按 而是 → 更像是/倒像/像是 → 是 归类
{
    my $p = 0;
    while (1) {
        my $s = index($t, $BUSHI, $p);
        last if $s < 0;
        $p = $s + length($BUSHI);
        next if _inq($s);
        my $win = substr($t, $s, length($BUSHI) + 24 * 4);
        if ($win =~ /^(?:\Q$BUSHI\E)(?:$CHAR){1,24}\Q$ERSHI\E/) {
            $patN{T1}++;
            $patSample{T1} //= _snippet($s, 18);
        }
        elsif ($win =~ /^(?:\Q$BUSHI\E)(?:$CHAR){1,24}(?:\Q$GENG\E|\Q$DAOX\E|\Q$XIANGS\E)/) {
            $patN{T2}++;
            $patSample{T2} //= _snippet($s, 18);
        }
        elsif ($win =~ /^(?:\Q$BUSHI\E)(?:$CHAR){1,24}(?:\Q$COMMA\E)?\Q$SHI\E/) {
            $patN{T1}++;
            $patSample{T1} //= _snippet($s, 18);
        }
    }
}
# T3：那不是X。那是Y
{
    my $p = 0;
    while (1) {
        my $s = index($t, $NABU, $p);
        last if $s < 0;
        $p = $s + length($NABU);
        next if _inq($s);
        my $win = substr($t, $s, length($NABU) + 20 * 4);
        if ($win =~ /^(?:\Q$NABU\E)(?:$CHAR){1,20}\Q$JUHAO\E(?:$WS)*\Q$NA\E/) {
            $patN{T3}++;
            $patSample{T3} //= _snippet($s, 18);
        }
    }
}
# T4 与其说…不如说
{
    my $p = 0;
    while (1) {
        my $s = index($t, $YQSHUO, $p);
        last if $s < 0;
        $p = $s + length($YQSHUO);
        next if _inq($s);
        my $win = substr($t, $s, length($YQSHUO) + 20 * 4);
        if ($win =~ /^(?:\Q$YQSHUO\E)(?:$CHAR){1,20}(?:\Q$COMMA\E)?\Q$BRSHUO\E/) {
            $patN{T4}++;
            $patSample{T4} //= _snippet($s, 16);
        }
    }
}
# T5 ，带着…
{
    my $p = 0;
    while (1) {
        my $s = index($t, $DAIZHE, $p);
        last if $s < 0;
        $p = $s + length($DAIZHE);
        next if _inq($s);
        $patN{T5}++;
        $patSample{T5} //= _snippet($s, 16);
    }
}
# T6 他/她知道…
{
    my $p = 0;
    while (1) {
        my $s = index($t, $ZHIDAO, $p);
        last if $s < 0;
        $p = $s + length($ZHIDAO);
        next if _inq($s);
        my $pre = $s >= 3 ? substr($t, $s - 3, 3) : "";
        if ($pre eq $TA || $pre eq $TA2) {
            $patN{T6}++;
            $patSample{T6} //= _snippet($s - 3, 16);
        }
    }
}

my @PATDEF = (
    ["T1", "不是A（而）是B", 0, $patN{T1}, $patSample{T1}],
    ["T2", "不是A更像是/倒像/像是B", 0, $patN{T2}, $patSample{T2}],
    ["T3", "那不是X。那是Y", 0, $patN{T3}, $patSample{T3}],
    ["T4", "与其说A不如说B", 1, $patN{T4}, $patSample{T4}],
    ["T5", "，带着…", 1, $patN{T5}, $patSample{T5}],
    ["T6", "他/她知道…", 1, $patN{T6}, $patSample{T6}],
);

print "总字数=$total\n";
for my $r (sort { $b->{perK} <=> $a->{perK} } @results) {
    printf "  [%s] %s: %.2f/千字 (%d次)%s\n", $r->{tier}, $r->{word}, $r->{perK}, $r->{n}, $r->{flag};
}
print "连环堆叠句: $stack 句 ($stackPer10k 句/万字)" . ($stack ? " | 示例: $stackSample" : "") . "\n";
print "毒级句式:\n";
for my $pd (@PATDEF) {
    my ($id, $label, $cap, $n, $smp) = @$pd;
    my $flag = ($n > $cap) ? " ❌" : "";
    my $line = sprintf("  [%s] %s: %d次%s", $id, $label, $n, $flag);
    $line .= " | 示例: $smp" if defined($smp) && $smp ne "";
    print "$line\n";
}

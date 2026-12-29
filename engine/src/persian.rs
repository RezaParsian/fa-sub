//! Persian subtitle post-processing, glossary replacements, VAD chunk planning,
//! word-timestamp grouping, balanced wrapping, and SRT / VTT / TXT writers.

use std::collections::HashSet;
use std::fs;
use std::path::Path;

#[derive(Clone, Debug, PartialEq)]
pub struct TimedWord {
    pub text: String,
    pub start: f64,
    pub end: f64,
    pub join: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Cue {
    pub start_ms: i64,
    pub end_ms: i64,
    pub text: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Chunk {
    pub index: usize,
    pub start: f64,
    pub end: f64,
}

#[derive(Clone, Debug)]
pub struct GlossaryRule {
    pub src: String,
    pub dst: String,
}

pub fn format_ts(ms: i64, sep: char) -> String {
    let ms = ms.max(0) as u64;
    let total_s = ms / 1000;
    let rem_ms = ms % 1000;
    let h = total_s / 3600;
    let m = (total_s % 3600) / 60;
    let s = total_s % 60;
    format!("{h:02}:{m:02}:{s:02}{sep}{rem_ms:03}")
}

fn is_persian_char(c: char) -> bool {
    ('\u{0600}'..='\u{06FF}').contains(&c)
}

fn is_word_char(c: char) -> bool {
    c.is_alphanumeric() || c == '_' || is_persian_char(c)
}

fn is_glossary_word_char(c: char) -> bool {
    is_word_char(c) || c == '\u{200c}'
}

fn is_cjk(c: char) -> bool {
    ('\u{3040}'..='\u{30ff}').contains(&c)
        || ('\u{3400}'..='\u{4dbf}').contains(&c)
        || ('\u{4e00}'..='\u{9fff}').contains(&c)
        || ('\u{f900}'..='\u{faff}').contains(&c)
}

fn is_bidi_control(c: char) -> bool {
    matches!(c, '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{feff}')
}

fn strip_non_speech_brackets(input: &str) -> String {
    let chars: Vec<char> = input.chars().collect();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if c == '[' || c == '(' {
            let close = if c == '[' { ']' } else { ')' };
            let mut found = None;
            let limit = (i + 34).min(chars.len());
            for j in (i + 1)..limit {
                if chars[j] == close {
                    found = Some(j);
                    break;
                }
                if chars[j] == '[' || chars[j] == '(' {
                    break;
                }
            }
            if let Some(j) = found {
                out.push(' ');
                i = j + 1;
                continue;
            }
        }
        out.push(c);
        i += 1;
    }
    out
}

pub fn normalize_persian(text: &str) -> String {
    let has_persian = text.chars().any(is_persian_char);
    let mut mapped = String::with_capacity(text.len());
    for c in text.chars() {
        let ch = match c {
            '\u{064a}' | '\u{0649}' | '\u{06d2}' => '\u{06cc}', // ي ى ے -> ی
            '\u{0643}' => '\u{06a9}',                           // ك -> ک
            '\u{06c1}' | '\u{06be}' => '\u{0647}',              // ہ ھ -> ه
            '\u{0688}' => '\u{062f}',                           // ڈ -> د
            '\u{0679}' => '\u{062a}',                           // ٹ -> ت
            '\u{0691}' => '\u{0631}',                           // ڑ -> ر
            '\u{06ba}' => '\u{0646}',                           // ں -> ن
            '♪' | '♫' => ' ',
            x if is_bidi_control(x) => continue,
            x if has_persian && is_cjk(x) => ' ',
            x => x,
        };
        mapped.push(ch);
    }

    let cleaned = strip_non_speech_brackets(&mapped);

    // Collapse ZWNJ runs and strip ZWNJ adjacent to whitespace/ends
    let mut zwnj_fixed = String::with_capacity(cleaned.len());
    let mut prev_zwnj = false;
    for c in cleaned.chars() {
        if c == '\u{200c}' {
            if !prev_zwnj {
                zwnj_fixed.push(c);
                prev_zwnj = true;
            }
        } else {
            prev_zwnj = false;
            zwnj_fixed.push(c);
        }
    }

    // Collapse whitespace & strip stray ZWNJ at token boundaries
    let words: Vec<&str> = zwnj_fixed
        .split_whitespace()
        .map(|w| w.trim_matches('\u{200c}'))
        .filter(|w| !w.is_empty())
        .collect();
    let joined = words.join(" ");

    // Remove spaces before punctuation: ، ؛ ؟ ! . , :
    let mut out = String::with_capacity(joined.len());
    let chars: Vec<char> = joined.chars().collect();
    for i in 0..chars.len() {
        if chars[i] == ' '
            && i + 1 < chars.len()
            && matches!(chars[i + 1], '،' | '؛' | '؟' | '!' | '.' | ',' | ':')
        {
            continue;
        }
        out.push(chars[i]);
    }
    out.trim().to_string()
}

fn norm_token(tok: &str) -> String {
    tok.chars()
        .filter(|&c| is_word_char(c))
        .flat_map(|c| c.to_lowercase())
        .collect()
}

pub fn collapse_repetitions(text: &str) -> String {
    let mut words: Vec<String> = text.split_whitespace().map(|s| s.to_string()).collect();
    if words.len() < 3 {
        return text.to_string();
    }
    let mut normed: Vec<String> = words.iter().map(|w| norm_token(w)).collect();

    let mut changed = true;
    while changed {
        changed = false;
        let n = words.len();
        let max_k = 6.min(n / 3);
        'outer: for k in 1..=max_k {
            let mut i = 0;
            let mut out_w: Vec<String> = Vec::with_capacity(n);
            let mut out_n: Vec<String> = Vec::with_capacity(n);
            while i < n {
                if i + k <= n && normed[i..i + k].iter().any(|s| !s.is_empty()) {
                    let mut reps = 1;
                    while i + (reps + 1) * k <= n
                        && normed[i + reps * k..i + (reps + 1) * k] == normed[i..i + k]
                    {
                        reps += 1;
                    }
                    if reps >= 3 {
                        out_w.extend_from_slice(&words[i..i + k]);
                        out_n.extend_from_slice(&normed[i..i + k]);
                        i += reps * k;
                        changed = true;
                        continue;
                    }
                }
                out_w.push(words[i].clone());
                out_n.push(normed[i].clone());
                i += 1;
            }
            if changed {
                words = out_w;
                normed = out_n;
                break 'outer;
            }
        }
    }
    words.join(" ")
}

fn is_meaningful(text: &str) -> bool {
    text.chars().any(is_word_char)
}

// ---------------------------------------------------------------------------
// Glossary
// ---------------------------------------------------------------------------

fn split_glossary_line(line: &str) -> Option<(&str, &str)> {
    for sep in ["=>", "->", "="] {
        if let Some(pos) = line.find(sep) {
            return Some((&line[..pos], &line[pos + sep.len()..]));
        }
    }
    None
}

pub fn load_glossary(path: &Path) -> Vec<GlossaryRule> {
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    let mut pairs: Vec<GlossaryRule> = Vec::new();
    for raw_line in raw.lines() {
        let line = raw_line.trim().trim_start_matches('\u{feff}');
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some((s, d)) = split_glossary_line(line) {
            let src = normalize_persian(s);
            let dst = normalize_persian(d);
            if !src.is_empty() {
                pairs.push(GlossaryRule { src, dst });
            }
        }
    }
    // Longest phrases first
    pairs.sort_by(|a, b| b.src.chars().count().cmp(&a.src.chars().count()));
    pairs
}

pub fn glossary_targets(path: &Path) -> Vec<String> {
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for raw_line in raw.lines() {
        let line = raw_line.trim().trim_start_matches('\u{feff}');
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some((_, d)) = split_glossary_line(line) {
            let dst = normalize_persian(d);
            if !dst.is_empty() && seen.insert(dst.clone()) {
                out.push(dst);
            }
        }
    }
    out
}

pub fn apply_glossary(text: &str, rules: &[GlossaryRule]) -> String {
    if rules.is_empty() {
        return text.to_string();
    }
    let mut cur = text.to_string();
    for rule in rules {
        cur = replace_whole_phrase_ci(&cur, &rule.src, &rule.dst);
    }
    cur.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn replace_whole_phrase_ci(text: &str, pat: &str, dst: &str) -> String {
    let t_chars: Vec<char> = text.chars().collect();
    let p_lower: Vec<char> = pat.to_lowercase().chars().collect();
    let p_len = p_lower.len();
    if p_len == 0 || t_chars.len() < p_len {
        return text.to_string();
    }
    let t_lower: Vec<char> = t_chars
        .iter()
        .map(|c| c.to_lowercase().next().unwrap_or(*c))
        .collect();

    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    while i < t_chars.len() {
        if i + p_len <= t_chars.len() && t_lower[i..i + p_len] == p_lower[..] {
            let left_ok = i == 0 || !is_glossary_word_char(t_chars[i - 1]);
            let right_ok =
                i + p_len == t_chars.len() || !is_glossary_word_char(t_chars[i + p_len]);
            if left_ok && right_ok {
                out.push_str(dst);
                i += p_len;
                continue;
            }
        }
        out.push(t_chars[i]);
        i += 1;
    }
    out
}

// ---------------------------------------------------------------------------
// VAD chunk planner
// ---------------------------------------------------------------------------

pub fn plan_chunks(
    segments: &[(f64, f64)],
    duration: f64,
    target_s: f64,
    max_s: f64,
) -> Vec<Chunk> {
    if duration <= 0.0 {
        return Vec::new();
    }
    if duration <= max_s || segments.is_empty() {
        if duration <= max_s {
            return vec![Chunk { index: 0, start: 0.0, end: round3(duration) }];
        }
        let mut chunks = Vec::new();
        let mut pos = 0.0;
        let mut idx = 0;
        while pos < duration - 0.5 {
            let end = duration.min(pos + target_s);
            chunks.push(Chunk { index: idx, start: round3(pos), end: round3(end) });
            pos = end;
            idx += 1;
        }
        return chunks;
    }

    let mut chunks = Vec::new();
    let n = segments.len();
    let mut i = 0;
    let mut chunk_start = 0.0;
    let min_s = 30.0f64.max(target_s * 0.6);

    while i < n {
        let mut best_split_idx = None;
        let mut best_gap = -1.0;
        let mut j = i;
        while j < n {
            let seg_end = segments[j].1;
            let elapsed = seg_end - chunk_start;
            let gap = if j + 1 < n {
                (segments[j + 1].0 - seg_end).max(0.0)
            } else {
                0.0
            };
            if elapsed >= min_s && j + 1 < n {
                let proximity = 1.0 - ((elapsed - target_s).abs() / target_s.max(1.0)).min(0.7);
                let score = gap * (0.5 + proximity);
                if score > best_gap {
                    best_gap = score;
                    best_split_idx = Some(j);
                }
            }
            if elapsed >= max_s {
                break;
            }
            j += 1;
        }

        if j >= n.saturating_sub(1) && (segments[n - 1].1 - chunk_start) <= max_s * 1.15 {
            chunks.push(Chunk { index: chunks.len(), start: round3(chunk_start), end: round3(duration) });
            break;
        }

        let split_idx = best_split_idx.unwrap_or_else(|| j.min(n - 1));
        if split_idx >= n - 1 {
            chunks.push(Chunk { index: chunks.len(), start: round3(chunk_start), end: round3(duration) });
            break;
        }

        let seg_end = segments[split_idx].1;
        let next_start = segments[split_idx + 1].0;
        let split_time = if next_start > seg_end {
            seg_end + ((next_start - seg_end) / 2.0).min(0.5)
        } else {
            seg_end
        }
        .clamp(chunk_start + 1.0, duration);

        chunks.push(Chunk { index: chunks.len(), start: round3(chunk_start), end: round3(split_time) });
        chunk_start = split_time;
        i = split_idx + 1;
    }

    if chunks.is_empty() {
        vec![Chunk { index: 0, start: 0.0, end: round3(duration) }]
    } else {
        chunks
    }
}

fn round3(v: f64) -> f64 {
    (v * 1000.0).round() / 1000.0
}

// ---------------------------------------------------------------------------
// Word timestamps -> Cues
// ---------------------------------------------------------------------------

fn ends_with_punct(s: &str, puncts: &[char]) -> bool {
    let trimmed = s.trim_end_matches(|c| matches!(c, '"' | '\'' | '»' | ')' | ']'));
    trimmed.chars().last().map_or(false, |c| puncts.contains(&c))
}

pub fn words_to_cues(
    words: &[TimedWord],
    offset_s: f64,
    max_chars: usize,
    max_gap_s: f64,
    max_dur_s: f64,
) -> Vec<Cue> {
    let mut tokens: Vec<(String, f64, f64)> = Vec::new();
    for w in words {
        let t = w.text.trim();
        if t.is_empty() {
            continue;
        }
        let start = w.start + offset_s;
        let end = w.end.max(w.start) + offset_s;
        if w.join {
            if let Some(last) = tokens.last_mut() {
                last.0.push_str(t);
                last.2 = last.2.max(end);
                continue;
            }
        }
        tokens.push((t.to_string(), start, end));
    }

    let mut groups: Vec<Vec<(String, f64, f64)>> = Vec::new();
    let mut cur: Vec<(String, f64, f64)> = Vec::new();
    let mut cur_len = 0usize;

    for tok in tokens {
        let tok_len = tok.0.chars().count();
        if let Some(prev) = cur.last() {
            let gap = tok.1 - prev.2;
            let new_len = cur_len + 1 + tok_len;
            let sent_end = ends_with_punct(&prev.0, &['.', '!', '?', '؟', '…']);
            let clause_end = ends_with_punct(&prev.0, &[',', '،', ';', '؛', ':']);
            let brk = gap > max_gap_s
                || new_len > max_chars
                || (tok.2 - cur[0].1) > max_dur_s
                || (sent_end && (cur_len as f64) >= (max_chars as f64) * 0.35)
                || (clause_end && (cur_len as f64) >= (max_chars as f64) * 0.6);
            if brk {
                groups.push(cur);
                cur = Vec::new();
                cur_len = 0;
            }
        }
        cur_len = if cur_len == 0 { tok_len } else { cur_len + 1 + tok_len };
        cur.push(tok);
    }
    if !cur.is_empty() {
        groups.push(cur);
    }

    let mut cues: Vec<Cue> = groups
        .into_iter()
        .map(|g| Cue {
            start_ms: (g[0].1 * 1000.0).round() as i64,
            end_ms: (g.last().unwrap().2 * 1000.0).round() as i64,
            text: g.iter().map(|t| t.0.as_str()).collect::<Vec<_>>().join(" "),
        })
        .collect();

    for i in 0..cues.len() {
        let limit = if i + 1 < cues.len() {
            cues[i + 1].start_ms
        } else {
            cues[i].end_ms + 1500
        };
        let want = (cues[i].end_ms + 200).max(cues[i].start_ms + 1200);
        cues[i].end_ms = cues[i].end_ms.max(want.min(limit));
    }
    cues
}

// ---------------------------------------------------------------------------
// Balanced wrapping, merging & timestamp repair
// ---------------------------------------------------------------------------

fn char_len(s: &str) -> usize {
    s.chars().count()
}

fn wrap_balanced_lines(words: &[&str], max_len: usize, max_lines: usize) -> Vec<String> {
    let full = words.join(" ");
    if char_len(&full) <= max_len || max_lines <= 1 || words.len() <= 1 {
        return vec![full];
    }
    if max_lines == 2 {
        let mut best_split = None;
        let mut best_diff = usize::MAX;
        for idx in 1..words.len() {
            let l1 = words[..idx].join(" ");
            let l2 = words[idx..].join(" ");
            let c1 = char_len(&l1);
            let c2 = char_len(&l2);
            if c1 <= max_len && c2 <= max_len {
                let diff = c1.abs_diff(c2);
                if diff < best_diff {
                    best_diff = diff;
                    best_split = Some(idx);
                }
            }
        }
        if let Some(idx) = best_split {
            return vec![words[..idx].join(" "), words[idx..].join(" ")];
        }
    }

    let mut lines = Vec::new();
    let mut cur: Vec<&str> = Vec::new();
    let mut cur_len = 0usize;
    for &w in words {
        let wl = char_len(w);
        let add = if cur.is_empty() { wl } else { wl + 1 };
        if !cur.is_empty() && cur_len + add > max_len {
            lines.push(cur.join(" "));
            cur = vec![w];
            cur_len = wl;
        } else {
            cur.push(w);
            cur_len += add;
        }
    }
    if !cur.is_empty() {
        lines.push(cur.join(" "));
    }
    lines
}

fn split_words_balanced<'a>(words: &[&'a str], max_chars: usize) -> Vec<Vec<&'a str>> {
    let full_len: usize = words.iter().map(|w| char_len(w)).sum::<usize>() + words.len().saturating_sub(1);
    if full_len <= max_chars || words.len() <= 1 {
        return vec![words.to_vec()];
    }

    let mut greedy: Vec<Vec<&str>> = Vec::new();
    let mut cur: Vec<&str> = Vec::new();
    let mut cur_len = 0usize;
    for &w in words {
        let wl = char_len(w);
        let add = if cur.is_empty() { wl } else { wl + 1 };
        if !cur.is_empty() && cur_len + add > max_chars {
            greedy.push(cur);
            cur = vec![w];
            cur_len = wl;
        } else {
            cur.push(w);
            cur_len += add;
        }
    }
    if !cur.is_empty() {
        greedy.push(cur);
    }

    let k = greedy.len();
    if k <= 1 {
        return greedy;
    }

    let target = full_len as f64 / k as f64;
    let mut balanced: Vec<Vec<&str>> = Vec::new();
    let mut cur: Vec<&str> = Vec::new();
    let mut cur_len = 0usize;
    let mut remaining_len = full_len;

    for (idx, &w) in words.iter().enumerate() {
        let wl = char_len(w);
        let add = if cur.is_empty() { wl } else { wl + 1 };
        let chunks_left = k.saturating_sub(balanced.len());
        if chunks_left > 1 && !cur.is_empty() {
            if cur_len + add > max_chars {
                balanced.push(cur);
                cur = vec![w];
                cur_len = wl;
                remaining_len = remaining_len.saturating_sub(wl + usize::from(idx > 0));
                continue;
            }
            let avg_needed = remaining_len as f64 / chunks_left as f64;
            if (cur_len as f64) >= avg_needed * 0.85
                && ((cur_len + add) as f64 - target).abs() > (cur_len as f64 - target).abs()
            {
                let rest_len: usize = words[idx..].iter().map(|x| char_len(x)).sum::<usize>()
                    + (words.len() - idx).saturating_sub(1);
                if rest_len <= (chunks_left - 1) * max_chars {
                    balanced.push(cur);
                    cur = vec![w];
                    cur_len = wl;
                    remaining_len = remaining_len.saturating_sub(wl + usize::from(idx > 0));
                    continue;
                }
            }
        }
        cur.push(w);
        cur_len += add;
        remaining_len = remaining_len.saturating_sub(wl + usize::from(idx > 0));
    }
    if !cur.is_empty() {
        balanced.push(cur);
    }
    balanced
}

fn split_cue_cleanly(cue: &Cue, max_len: usize, max_lines: usize) -> Vec<Cue> {
    let words: Vec<&str> = cue.text.split_whitespace().collect();
    if words.is_empty() {
        return Vec::new();
    }
    let max_cue_chars = max_len * max_lines.max(1);
    let chunks = split_words_balanced(&words, max_cue_chars);
    if chunks.len() == 1 {
        let lines = wrap_balanced_lines(&chunks[0], max_len, max_lines);
        return vec![Cue { start_ms: cue.start_ms, end_ms: cue.end_ms, text: lines.join("\n") }];
    }

    let total_dur = (cue.end_ms - cue.start_ms).max((chunks.len() as i64) * 400);
    let weights: Vec<usize> = chunks.iter().map(|ch| char_len(&ch.join(" ")).max(1)).collect();
    let total_w: usize = weights.iter().sum();

    let mut out = Vec::with_capacity(chunks.len());
    let mut cur_start = cue.start_ms;
    let mut acc_w = 0usize;
    for (idx, (ch, w)) in chunks.iter().zip(weights.iter()).enumerate() {
        acc_w += *w;
        let cur_end = if idx + 1 == chunks.len() {
            cue.start_ms + total_dur
        } else {
            let e = cue.start_ms + ((total_dur as f64) * (acc_w as f64) / (total_w as f64)).round() as i64;
            e.max(cur_start + 300)
        };
        let lines = wrap_balanced_lines(ch, max_len, max_lines);
        out.push(Cue { start_ms: cur_start, end_ms: cur_end, text: lines.join("\n") });
        cur_start = cur_end;
    }
    out
}

pub fn merge_and_clean(
    raw_cues: &[Cue],
    max_len: usize,
    max_lines: usize,
    rtl_mark: bool,
    is_persian: bool,
    glossary_rules: &[GlossaryRule],
) -> Vec<Cue> {
    let mut cleaned: Vec<Cue> = Vec::new();
    let mut prev_norm = String::new();
    let mut repeat_streak = 0usize;

    for cue in raw_cues {
        let mut text = if is_persian {
            normalize_persian(&cue.text)
        } else {
            cue.text.split_whitespace().collect::<Vec<_>>().join(" ")
        };
        text = collapse_repetitions(&text);
        if is_persian && !glossary_rules.is_empty() {
            text = apply_glossary(&text, glossary_rules);
        }
        if !is_meaningful(&text) {
            continue;
        }

        let norm_key = norm_token(&text);
        if !norm_key.is_empty() && norm_key == prev_norm {
            repeat_streak += 1;
            if repeat_streak >= 1
                && cleaned
                    .last()
                    .map_or(true, |last| cue.start_ms - last.end_ms < 4000)
            {
                continue;
            }
        } else {
            prev_norm = norm_key;
            repeat_streak = 0;
        }

        let start_ms = cue.start_ms.max(0);
        let mut end_ms = cue.end_ms;
        if end_ms <= start_ms {
            let est = (char_len(&text) as i64 * 65).clamp(700, 4500);
            end_ms = start_ms + est;
        }

        cleaned.extend(split_cue_cleanly(&Cue { start_ms, end_ms, text }, max_len, max_lines));
    }

    cleaned.sort_by_key(|c| (c.start_ms, c.end_ms));

    let mut final_cues: Vec<Cue> = Vec::with_capacity(cleaned.len());
    for mut cue in cleaned {
        if let Some(prev) = final_cues.last_mut() {
            if cue.start_ms < prev.end_ms {
                if cue.start_ms > prev.start_ms + 250 {
                    prev.end_ms = cue.start_ms;
                } else {
                    cue.start_ms = prev.end_ms;
                }
            }
            if cue.end_ms <= cue.start_ms {
                cue.end_ms = cue.start_ms + 400;
            }
        }
        if rtl_mark {
            cue.text = cue
                .text
                .lines()
                .map(|ln| {
                    if ln.chars().any(is_persian_char) {
                        format!("\u{200f}{ln}")
                    } else {
                        ln.to_string()
                    }
                })
                .collect::<Vec<_>>()
                .join("\n");
        }
        final_cues.push(cue);
    }
    final_cues
}

// ---------------------------------------------------------------------------
// Atomic writers: SRT, VTT, TXT
// ---------------------------------------------------------------------------

fn write_atomic(path: &Path, content: &str) -> Result<(), String> {
    let tmp = path.with_file_name(format!(
        "{}.tmp",
        path.file_name().and_then(|s| s.to_str()).unwrap_or("out")
    ));
    fs::write(&tmp, content).map_err(|e| format!("cannot write {}: {e}", tmp.display()))?;
    fs::rename(&tmp, path).map_err(|e| format!("cannot rename to {}: {e}", path.display()))?;
    Ok(())
}

pub fn write_srt(cues: &[Cue], path: &Path) -> Result<(), String> {
    let mut out = String::new();
    for (idx, cue) in cues.iter().enumerate() {
        if idx > 0 {
            out.push('\n');
        }
        out.push_str(&format!(
            "{}\n{} --> {}\n{}\n",
            idx + 1,
            format_ts(cue.start_ms, ','),
            format_ts(cue.end_ms, ','),
            cue.text
        ));
    }
    write_atomic(path, &out)
}

pub fn write_vtt(cues: &[Cue], path: &Path) -> Result<(), String> {
    let mut out = String::from("WEBVTT\n\n");
    for (idx, cue) in cues.iter().enumerate() {
        if idx > 0 {
            out.push('\n');
        }
        out.push_str(&format!(
            "{} --> {}\n{}\n",
            format_ts(cue.start_ms, '.'),
            format_ts(cue.end_ms, '.'),
            cue.text
        ));
    }
    write_atomic(path, &out)
}

pub fn write_txt(cues: &[Cue], path: &Path) -> Result<(), String> {
    let parts: Vec<String> = cues
        .iter()
        .map(|c| c.text.replace('\n', " ").trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    let content = if parts.is_empty() {
        String::new()
    } else {
        format!("{}\n", parts.join(" "))
    };
    write_atomic(path, &content)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_normalize_persian() {
        assert_eq!(normalize_persian("كتاب عربي و يادگيري"), "کتاب عربی و یادگیری");
        assert_eq!(normalize_persian("سلام ، خوبی ؟"), "سلام، خوبی؟");
        assert_eq!(
            normalize_persian("می\u{200c}\u{200c}خواهم \u{200c} بروم ♪ [موزیک]"),
            "می\u{200c}خواهم بروم"
        );
    }

    #[test]
    fn test_collapse_repetitions() {
        assert_eq!(
            collapse_repetitions("اینجا به اینجا به اینجا به اینجا به بریم"),
            "اینجا به بریم"
        );
        assert_eq!(collapse_repetitions("سلام سلام"), "سلام سلام");
    }

    #[test]
    fn test_glossary() {
        let rules = vec![
            GlossaryRule { src: "برنامه سک".into(), dst: "برنامه\u{200c}نویس فول\u{200c}استک".into() },
            GlossaryRule { src: "فول سگ".into(), dst: "فول\u{200c}استک".into() },
            GlossaryRule { src: "لارو".into(), dst: "لاراول".into() },
        ];
        assert_eq!(
            apply_glossary("من فول سگ و لارو کار میکنم", &rules),
            "من فول\u{200c}استک و لاراول کار میکنم"
        );
    }

    #[test]
    fn test_words_to_cues_and_merge() {
        let words = vec![
            TimedWord { text: "سلام".into(), start: 0.2, end: 0.5, join: false },
            TimedWord { text: "،".into(), start: 0.5, end: 0.55, join: true },
            TimedWord { text: "خوبی؟".into(), start: 0.6, end: 1.0, join: false },
            TimedWord { text: "شروع".into(), start: 2.5, end: 2.9, join: false },
            TimedWord { text: "می\u{200c}کنیم.".into(), start: 3.0, end: 3.5, join: false },
        ];
        let cues = words_to_cues(&words, 0.0, 42, 0.8, 7.0);
        assert_eq!(cues.len(), 2);
        assert_eq!(cues[0].text, "سلام، خوبی؟");
        assert_eq!(cues[1].text, "شروع می\u{200c}کنیم.");
        assert!(cues[0].end_ms <= cues[1].start_ms);

        let cleaned = merge_and_clean(&cues, 42, 1, true, true, &[]);
        assert!(cleaned[0].text.starts_with('\u{200f}'));
    }

    #[test]
    fn test_plan_chunks() {
        let segs = [(0.0, 50.0), (52.0, 110.0), (113.0, 175.0), (178.0, 250.0), (252.0, 320.0)];
        let chunks = plan_chunks(&segs, 325.0, 180.0, 240.0);
        assert_eq!(chunks.len(), 2);
        assert_eq!(chunks[0].start, 0.0);
        assert!(chunks[0].end >= 175.0 && chunks[0].end <= 178.0);
        assert_eq!(chunks[1].end, 325.0);
    }
}

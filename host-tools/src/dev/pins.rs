pub fn is_commit(text: &str) -> bool {
    text.len() == 40 && text.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub fn fields<'a>(text: &'a str, repo: &str) -> Vec<Vec<&'a str>> {
    let lines = text.lines().map(|l| l.split_whitespace().collect::<Vec<_>>());
    lines.filter(|l| l.first() == Some(&repo)).collect()
}

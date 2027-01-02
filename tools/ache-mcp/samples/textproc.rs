// String processing; ASCII only, so byte and char views agree.
fn shout(s: &str) -> String {
    s.trim().to_uppercase() + "!"
}

fn count_vowels(s: &str) -> i64 {
    let lower = s.to_lowercase();
    let mut total = 0;
    for b in lower.bytes() {
        if b == b'a' || b == b'e' || b == b'i' || b == b'o'
            || b == b'u' {
            total += 1;
        }
    }
    total
}

fn first_word(s: &str) -> String {
    s.split_whitespace().next().unwrap_or("").to_string()
}

fn report(text: &str) -> String {
    let words: Vec<&str> = text.split_whitespace().collect();
    format!("{} words, first: {}", words.len(), first_word(text))
}

fn main() {
    println!("{}", shout("  Hello, Ache  "));
    println!("{}", count_vowels("Hello, Ache"));
    println!("{}", first_word("  small language fast"));
    println!("{}", report("one two two three three three"));
    println!("{} {}", "banana".replacen("na", "NA", 1),
             "banana".replace("na", "NA"));
    println!("{} {} {} {}", "x".repeat(3), "ache".contains("ch"),
             "ache".starts_with("ac"), "ache".ends_with("che"));
    let parts: Vec<&str> = "ache,is,here".split(',').collect();
    println!("{}", parts.join("-"));
    let word = "ache-lang";
    println!("{} {}", &word[0..4], word.len());
}

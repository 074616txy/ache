// Word frequency; map output goes through sorted keys only.
use std::collections::HashMap;

fn main() {
    let text = "the cat the dog the bird cat";
    let words: Vec<&str> = text.split_whitespace().collect();
    let mut counts: HashMap<String, i64> = HashMap::new();
    for w in &words {
        *counts.entry(w.to_string()).or_insert(0) += 1;
    }
    let mut keys: Vec<String> = counts.keys().cloned().collect();
    keys.sort();
    for k in &keys {
        println!("{} {}", k, counts[k]);
    }
    println!("{} distinct, {} total", counts.len(), words.len());
    println!("{} {}", counts.get("cat").copied().unwrap_or(0),
             counts.get("fish").copied().unwrap_or(0));
    println!("{} {}", counts.contains_key("dog"),
             counts.contains_key("fish"));
    let mut best = "";
    let mut best_n = 0;
    for w in &words {
        if counts[*w] > best_n {
            best = *w;
            best_n = counts[*w];
        }
    }
    println!("{}", best);
}

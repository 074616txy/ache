// Vec statistics; the Vec never leaves main.
fn main() {
    let mut xs = vec![10, 9, 100, 2, 7, 7, -3];
    xs.push(5);
    println!("{}", xs.len());
    let mut total = 0;
    let mut lo = xs[0];
    let mut hi = xs[0];
    for &x in &xs {
        total += x;
        if x < lo {
            lo = x;
        }
        if x > hi {
            hi = x;
        }
    }
    println!("{}", total);
    println!("{} {}", lo, hi);
    println!("{}", total as f64 / xs.len() as f64);
    let mut evens = 0;
    let mut even_sum = 0;
    for &x in &xs {
        if x % 2 == 0 {
            evens += 1;
            even_sum += x;
        }
    }
    println!("{} {}", evens, even_sum);
    xs.sort();
    println!("{} {} {}", xs[0], xs[xs.len() / 2], xs[xs.len() - 1]);
    let mut label = String::new();
    for &x in &xs {
        if !label.is_empty() {
            label.push_str(",");
        }
        label.push_str(&x.to_string());
    }
    println!("{}", label);
    println!("{} {}", xs.pop().unwrap(), xs.len());
    println!("{}", xs.contains(&7));
}

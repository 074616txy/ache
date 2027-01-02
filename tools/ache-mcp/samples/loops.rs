// Expression-oriented control flow.
fn parity(n: i64) -> String {
    if n % 2 == 0 {
        "even".to_string()
    } else {
        "odd".to_string()
    }
}

fn main() {
    println!("{} {}", parity(7), parity(8));
    let mut squares = 0;
    for i in 1..=10 {
        squares += i * i;
    }
    println!("{}", squares);
    let mut label = String::new();
    for i in 0..20 {
        if i % 3 != 0 {
            continue;
        }
        if !label.is_empty() {
            label.push_str(" ");
        }
        label.push_str(&i.to_string());
    }
    println!("{}", label);
    let mut i = 0;
    let found = loop {
        i += 1;
        if i * i > 50 {
            break i * i;
        }
    };
    println!("{} {}", i, found);
    let mut n = 1;
    let mut total = 0;
    while n <= 100 {
        if n % 7 == 0 {
            total += n;
        }
        n += 1;
    }
    println!("{}", total);
    let x = 5;
    let x = {
        let t = x * 2;
        t + 3
    };
    let word = match x {
        13 => "thirteen",
        _ => "other",
    };
    println!("{} {}", x, word);
    let mut pairs = 0;
    for a in 0..5 {
        for b in 0..5 {
            if b > a {
                break;
            }
            pairs += 1;
        }
    }
    println!("{}", pairs);
}

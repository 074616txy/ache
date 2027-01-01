// Recursion and scalar helpers.
fn fib(n: i64) -> i64 {
    if n < 2 {
        return n;
    }
    fib(n - 1) + fib(n - 2)
}

fn euclid(a0: i64, b0: i64) -> i64 {
    let mut a = a0;
    let mut b = b0;
    while b != 0 {
        let t = b;
        b = a % b;
        a = t;
    }
    a
}

fn is_prime(n: i64) -> bool {
    if n < 2 {
        return false;
    }
    let mut i = 2;
    while i * i <= n {
        if n % i == 0 {
            return false;
        }
        i += 1;
    }
    true
}

fn prime_sum(limit: i64) -> i64 {
    let mut total = 0;
    let mut count = 0;
    for n in 2..limit {
        if is_prime(n) {
            total += n;
            count += 1;
        }
    }
    total + count
}

fn main() {
    println!("{}", fib(20));
    let mut label = String::new();
    for i in 0..10 {
        if i > 0 {
            label.push_str(" ");
        }
        label.push_str(&fib(i).to_string());
    }
    println!("{}", label);
    println!("{}", euclid(1071, 462));
    println!("{} {}", is_prime(97), is_prime(91));
    println!("{}", prime_sum(50));
    println!("{}", -7 / 2);
    println!("{}", -7 % 2);
}

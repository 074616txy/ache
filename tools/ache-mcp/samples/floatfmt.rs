// Float formatting: Rust Display never uses an exponent and
// drops a trailing .0; {:.n} is fixed-point.
fn ratio(a: f64, b: f64) -> f64 {
    a / b
}

fn main() {
    println!("{}", ratio(7.0, 2.0));
    println!("{}", ratio(6.0, 3.0));
    println!("{}", 0.1 + 0.2);
    println!("{:.2} {:.3}", 3.14159, 3.14159);
    println!("{:.4} {:.2}", ratio(2.0, 3.0), 2.0);
    println!("{}", 1e20_f64);
    println!("{}", 1e-7_f64);
    println!("{} {:.2}", -0.0_f64, -0.0_f64);
    println!("{} {} {}", ratio(1.0, 0.0), ratio(-1.0, 0.0),
             ratio(0.0, 0.0));
    println!("{:.6}", 2.0_f64.sqrt());
    println!("{} {} {}", (-2.5_f64).abs(), 2.7_f64.floor(),
             2.1_f64.ceil());
    println!("{} {}", 7.9_f64 as i64, -7.9_f64 as i64);
}

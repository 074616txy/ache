// Struct with an impl block.
struct Counter {
    value: i64,
    step: i64,
}

impl Counter {
    fn new(start: i64, step: i64) -> Counter {
        Counter { value: start, step: step }
    }
    fn bump(&mut self) {
        self.value += self.step;
    }
    fn add(&mut self, n: i64) {
        self.value += n;
    }
    fn get(&self) -> i64 {
        self.value
    }
    fn is_even(&self) -> bool {
        self.value % 2 == 0
    }
    fn scaled(&self, k: i64) -> i64 {
        self.get() * k
    }
}

fn main() {
    let mut c = Counter::new(10, 3);
    c.bump();
    println!("{}", c.get());
    c.bump();
    c.add(4);
    println!("{}", c.get());
    println!("{}", c.is_even());
    println!("{}", c.scaled(2));
    let mut d = Counter::new(1, 10);
    d.bump();
    println!("{} {}", d.get(), c.get());
}

// Enum with payloads and match.
const PI: f64 = 3.14159;

#[derive(Clone, Copy, PartialEq)]
enum Shape {
    Circle(f64),
    Square(f64),
    Point,
}

fn area(s: Shape) -> f64 {
    match s {
        Shape::Circle(r) => PI * r * r,
        Shape::Square(side) => side * side,
        Shape::Point => 0.0,
    }
}

fn name(s: Shape) -> String {
    match s {
        Shape::Circle(_) => "circle".to_string(),
        Shape::Square(_) => "square".to_string(),
        Shape::Point => "point".to_string(),
    }
}

fn grade(score: i64) -> String {
    match score {
        100 => "perfect".to_string(),
        0 => "zero".to_string(),
        _ => "somewhere in between".to_string(),
    }
}

fn main() {
    let c = Shape::Circle(2.0);
    println!("{}", area(c));
    println!("{}", area(Shape::Square(3.0)));
    println!("{}", area(Shape::Point));
    println!("{} {} {}", name(c), name(Shape::Square(1.0)),
             name(Shape::Point));
    println!("{}", grade(100));
    println!("{}", grade(55));
    println!("{} {}", c == Shape::Circle(2.0),
             c == Shape::Square(2.0));
}

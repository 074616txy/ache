"""A tiny geometry type."""


class Rect:
    def __init__(self, w: int, h: int):
        self.w = w
        self.h = h

    def area(self) -> int:
        return self.w * self.h

    def scale(self, k: int) -> int:
        return self.area() * k * k


if __name__ == "__main__":
    r = Rect(3, 4)
    print(r.area())
    print(r.scale(2))
    print(r.w + r.h)

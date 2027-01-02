"""Small number-theory helpers."""


def euclid(a: int, b: int) -> int:
    while b != 0:
        t = b
        b = a % b
        a = t
    return a


def is_prime(n: int) -> bool:
    if n < 2:
        return False
    i = 2
    while i * i <= n:
        if n % i == 0:
            return False
        i += 1
    return True


def prime_sum(limit: int) -> int:
    primes: list[int] = []
    total = 0
    for n in range(2, limit):
        if is_prime(n):
            primes.append(n)
            total += n
    return total + len(primes)


def bucket(n: int, size: int) -> int:
    return n // size


if __name__ == "__main__":
    print(euclid(1071, 462))
    print(is_prime(97))
    print(prime_sum(50))
    print(bucket(-7, 2))
    print(-7 % 2)

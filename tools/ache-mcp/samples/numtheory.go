// Small number-theory helpers.
package main

import "fmt"

func euclid(a int, b int) int {
	for b != 0 {
		t := b
		b = a % b
		a = t
	}
	return a
}

func isPrime(n int) bool {
	if n < 2 {
		return false
	}
	i := 2
	for i*i <= n {
		if n%i == 0 {
			return false
		}
		i += 1
	}
	return true
}

func primeSum(limit int) int {
	primes := []int{}
	total := 0
	for n := 2; n < limit; n++ {
		if isPrime(n) {
			primes = append(primes, n)
			total += n
		}
	}
	return total + len(primes)
}

func bucket(n int, size int) int {
	return n / size
}

func ratio(a float64, b float64) float64 {
	return a / b
}

func main() {
	fmt.Println(euclid(1071, 462))
	fmt.Println(isPrime(97), isPrime(91))
	fmt.Println(primeSum(50))
	fmt.Println(bucket(-7, 2))
	fmt.Println(-7 % 2)
	fmt.Println(ratio(7, 2), ratio(6, 3))
}

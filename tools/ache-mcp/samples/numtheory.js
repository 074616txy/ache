// Small number-theory helpers.

function euclid(a, b) {
  while (b !== 0) {
    const t = b;
    b = a % b;
    a = t;
  }
  return a;
}

function isPrime(n) {
  if (n < 2) {
    return false;
  }
  let i = 2;
  while (i * i <= n) {
    if (n % i === 0) {
      return false;
    }
    i += 1;
  }
  return true;
}

function primeSum(limit) {
  const primes = [];
  let total = 0;
  for (let n = 2; n < limit; n++) {
    if (isPrime(n)) {
      primes.push(n);
      total += n;
    }
  }
  return total + primes.length;
}

function ratio(a, b) {
  return a / b;
}

console.log(euclid(1071, 462));
console.log(isPrime(97), isPrime(91));
console.log(primeSum(50));
console.log(ratio(7, 2), ratio(6, 3));
console.log(-7 % 2, Math.floor(-2.5), Math.round(-2.5));

// Text statistics over plain strings.

function countVowels(s) {
  let total = 0;
  for (let i = 0; i < s.length; i++) {
    const c = s[i].toLowerCase();
    if (c === "a" || c === "e" || c === "i" || c === "o" || c === "u") {
      total += 1;
    }
  }
  return total;
}

function shout(s) {
  return s.trim().toUpperCase() + "!";
}

function firstWord(s) {
  const parts = s.trim().split(" ");
  return parts[0];
}

function describe(name, score) {
  return `${name} scored ${score} (${score / 2} per half)`;
}

console.log(countVowels("Hello, Ache"));
console.log(shout("  ache  "));
console.log(firstWord("  small language fast"));
console.log(describe("ache", 9));
console.log("banana".replace("na", "NA"), "banana".replaceAll("na", "NA"));
console.log("abc".slice(1, -1), "abcdef".substring(4, 1));
console.log(parseInt("42px"), parseFloat("2.5x"), "x".repeat(3));

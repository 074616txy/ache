// Word-frequency text statistics.
package main

import (
	"fmt"
	"strings"
)

func countVowels(s string) int {
	lower := strings.ToLower(s)
	total := 0
	for i := 0; i < len(lower); i++ {
		c := lower[i]
		if c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u' {
			total += 1
		}
	}
	return total
}

func shout(s string) string {
	return strings.ToUpper(strings.TrimSpace(s)) + "!"
}

func firstWord(s string) string {
	parts := strings.Fields(s)
	return parts[0]
}

func topWord(text string) string {
	counts := map[string]int{}
	words := strings.Fields(strings.ToLower(text))
	for _, w := range words {
		counts[w] = counts[w] + 1
	}
	// Scan words in input order, not map order: Go map iteration
	// is randomized, and ties must break deterministically.
	best := ""
	bestN := 0
	for _, w := range words {
		if counts[w] > bestN {
			best = w
			bestN = counts[w]
		}
	}
	return best
}

func report(text string) string {
	words := strings.Fields(text)
	return fmt.Sprintf("%d words, top: %s", len(words), topWord(text))
}

func main() {
	fmt.Println(countVowels("Hello, Ache"))
	fmt.Println(shout("  ache  "))
	fmt.Println(firstWord("  small language fast"))
	fmt.Println(topWord("the cat the dog the bird"))
	fmt.Println(report("one two two three three three"))
	fmt.Println(strings.Replace("banana", "na", "NA", 1), strings.ReplaceAll("banana", "na", "NA"))
	fmt.Println(strings.Repeat("x", 3), strings.Contains("ache", "ch"), strings.HasPrefix("ache", "ac"))
}

// Slice, map, and struct work. Slices and maps stay inside one
// function: Ache arrays/maps cannot cross a function boundary yet.
package main

import (
	"fmt"
	"sort"
	"strings"
)

type Rect struct {
	W int
	H int
}

func (r Rect) Area() int {
	return r.W * r.H
}

func (r Rect) Scale(k int) int {
	return r.Area() * k * k
}

func sortedSum() int {
	nums := []int{10, 9, 100, 2}
	n := len(nums)
	for i := 0; i < n; i++ {
		for j := 0; j+1 < n-i; j++ {
			if nums[j] > nums[j+1] {
				t := nums[j]
				nums[j] = nums[j+1]
				nums[j+1] = t
			}
		}
	}
	total := 0
	for _, x := range nums {
		total += x
	}
	last := nums[len(nums)-1]
	nums = nums[:len(nums)-1]
	fmt.Println(nums[0], last, len(nums))
	return total
}

func main() {
	words := []string{"pear", "fig", "banana"}
	sort.Strings(words)
	fmt.Println(strings.Join(words, ","))
	fmt.Println(sortedSum())
	label := ""
	for _, w := range words {
		label += w + ";"
	}
	fmt.Println(label)

	counts := map[string]int{}
	for _, w := range []string{"pear", "fig", "pear", "banana", "fig", "pear"} {
		counts[w] = counts[w] + 1
	}
	keys := []string{}
	for k := range counts {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		fmt.Println(k, counts[k])
	}

	r := Rect{W: 3, H: 4}
	fmt.Println(r.Area())
	fmt.Println(r.Scale(2))
	fmt.Println(r.W + r.H)
}

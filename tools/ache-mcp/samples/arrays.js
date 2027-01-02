// Array work stays inside one function or at top level: Ache
// arrays cannot cross a function boundary yet.

function sortedSum() {
  const nums = [10, 9, 100, 2];
  const n = nums.length;
  for (let i = 0; i < n; i++) {
    for (let j = 0; j + 1 < n - i; j++) {
      if (nums[j] > nums[j + 1]) {
        const t = nums[j];
        nums[j] = nums[j + 1];
        nums[j + 1] = t;
      }
    }
  }
  let total = 0;
  for (const x of nums) {
    total += x;
  }
  console.log(nums[0], nums[3], nums.pop(), nums.length);
  return total;
}

const words = ["pear", "fig", "banana"];
words.sort();
console.log(words.join(","));
console.log(sortedSum());
let label = "";
for (const w of words) {
  label += w + ";";
}
console.log(label);

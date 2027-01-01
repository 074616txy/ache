"""Word-frequency text statistics."""


def top_word(text: str) -> str:
    counts = {}
    words = text.lower().split()
    for w in words:
        if w in counts:
            counts[w] = counts[w] + 1
        else:
            counts[w] = 1
    best = ""
    best_n = 0
    for k in counts.keys():
        if counts[k] > best_n:
            best = k
            best_n = counts[k]
    return best


def report(text: str) -> str:
    words = text.split()
    return f"{len(words)} words, top: {top_word(text)}"


def shout(text: str, times: int) -> str:
    return text.upper() * times


if __name__ == "__main__":
    print(top_word("the cat the dog the bird"))
    print(report("one two two three three three"))
    print(shout("ache ", 3))

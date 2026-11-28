// Prints FindAllStringIndex for each (pattern, text) line pair from stdin, in rune offsets.
package main

import (
	"bufio"
	"fmt"
	"os"
	"regexp"
	"strconv"
	"unicode/utf8"
)

func main() {
	sc := bufio.NewScanner(os.Stdin)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for sc.Scan() {
		p, _ := strconv.Unquote(sc.Text())
		sc.Scan()
		t, _ := strconv.Unquote(sc.Text())
		re, err := regexp.Compile(p)
		if err != nil {
			fmt.Println("ERR")
			continue
		}
		out := "["
		if os.Getenv("CAPS") != "" {
			for i, m := range re.FindAllStringSubmatchIndex(t, -1) {
				if i > 0 {
					out += ", "
				}
				out += "["
				for g := 0; g < len(m)/2; g++ {
					if g > 0 {
						out += ", "
					}
					if m[2*g] < 0 {
						out += "None"
					} else {
						// the group's text as code points, so display escaping can't differ
						out += "Some(["
						for k, r := range []rune(t[m[2*g]:m[2*g+1]]) {
							if k > 0 {
								out += ", "
							}
							out += strconv.Itoa(int(r))
						}
						out += "])"
					}
				}
				out += "]"
			}
			fmt.Println(out + "]")
			continue
		}
		for i, m := range re.FindAllStringIndex(t, -1) {
			if i > 0 {
				out += ", "
			}
			out += fmt.Sprintf("(%d, %d)", utf8.RuneCountInString(t[:m[0]]), utf8.RuneCountInString(t[:m[1]]))
		}
		fmt.Println(out + "]")
	}
}

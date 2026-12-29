# src/template/parser.nu
# Template syntax: `{{ name }}`, `{{ path.to.var }}`, `{{ secret.KEY }}`; `\{{` is a literal `{{`

# One match = text before + escape | placeholder | stray `{{` | end of input
const TOKEN_RE = '(?s)(?<pre>.*?)(?:(?<esc>\\\{\{)|(?<ph>\{\{\s*(?<name>[A-Za-z_][A-Za-z0-9_-]*(?:\.[A-Za-z_][A-Za-z0-9_-]*)*)\s*\}\})|(?<bad>\{\{)|$)'

def count-newlines [text: string]: nothing -> int {
    ($text | split row "\n" | length) - 1
}

# Single pass over the text; refs are the unique placeholder names in order of appearance
export def parse-template [text: string]: nothing -> record<tokens: list<record<kind: string, value: string, line: int>>, refs: list<string>, errors: list<record<line: int, detail: string>>> {
    mut tokens = []
    mut errors = []
    mut line = 1
    for m in ($text | parse --regex $TOKEN_RE) {
        if $m.pre != "" {
            $tokens = ($tokens | append { kind: "text", value: $m.pre, line: $line })
            $line = $line + (count-newlines $m.pre)
        }
        if ($m.esc | default "") != "" {
            $tokens = ($tokens | append { kind: "text", value: "{{", line: $line })
        } else if ($m.ph | default "") != "" {
            $tokens = ($tokens | append { kind: "var", value: $m.name, line: $line })
            $line = $line + (count-newlines $m.ph)
        } else if ($m.bad | default "") != "" {
            $errors = ($errors | append { line: $line, detail: "invalid placeholder after '{{' (write '\\{{' for a literal '{{')" })
        }
    }
    let refs = ($tokens | where kind == "var" | get value | uniq)
    { tokens: $tokens, refs: $refs, errors: $errors }
}

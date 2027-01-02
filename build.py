# index.src.html -> index.html : inline scripts turned into older JavaScript so old phones can run them
import re, subprocess, sys
src = open("index.src.html").read()
def tr(m):
    code = m.group(1)
    if "ES5 only" in code: return m.group(0)
    r = subprocess.run(["npx", "--yes", "esbuild", "--loader=js", "--target=chrome58", "--log-level=error"], input=code, capture_output=True, text=True)
    if r.returncode: sys.exit(r.stderr)
    return "<script>\n" + r.stdout + "</script>"
out = re.sub(r"<script>\n?(.*?)</script>", tr, src, flags=re.S)
open("index.html", "w").write(out)
print("built", len(out))

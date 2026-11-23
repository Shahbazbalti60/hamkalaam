"""Demo clean-up. Run from the hamkalaam folder:
   <python> tools\finalize_demo.py
Prints what it changed. Safe to run twice."""
import os, re, sys

ROOT = os.getcwd()
def p(*a): return os.path.join(ROOT, *a)

def read(path):
    with open(path, 'r', encoding='utf-8', newline='') as f:
        return f.read()

def write(path, text):
    with open(path, 'w', encoding='utf-8', newline='') as f:
        f.write(text)

def remove_widget_with_title(text, title):
    """Removes the whole widget whose body contains title: '<title>'."""
    m = re.search(r"title:\s*'" + re.escape(title) + r"'", text)
    if not m:
        return text, False
    # walk back to the line that opens the widget, e.g. "_AdminActionCard("
    lines_start = text.rfind('\n', 0, m.start())
    pos = m.start()
    opener = None
    while True:
        ls = text.rfind('\n', 0, pos)
        line = text[ls + 1:pos if pos != m.start() else m.start()]
        line_full_end = text.find('\n', ls + 1)
        line_full = text[ls + 1:line_full_end]
        if re.match(r"^\s*(const\s+)?_?[A-Z]\w*\(\s*$", line_full):
            opener = ls + 1
            break
        if ls <= 0:
            return text, False
        pos = ls
    open_paren = text.index('(', opener)
    depth, i, in_str = 0, open_paren, None
    while i < len(text):
        c = text[i]
        if in_str:
            if c == '\\': i += 2; continue
            if c == in_str: in_str = None
        elif c in '\'"': in_str = c
        elif c == '(': depth += 1
        elif c == ')':
            depth -= 1
            if depth == 0: break
        i += 1
    end = i + 1
    if end < len(text) and text[end] == ',': end += 1
    while end < len(text) and text[end] in ' \t': end += 1
    if end < len(text) and text[end] == '\r': end += 1
    if end < len(text) and text[end] == '\n': end += 1
    start = opener
    # also drop a SizedBox spacer line right before the widget
    prev_end = start - 1
    prev_start = text.rfind('\n', 0, prev_end) + 1
    if re.match(r"^\s*(const\s+)?SizedBox\([^)]*\),\s*$", text[prev_start:prev_end].rstrip('\r')):
        start = prev_start
    return text[:start] + text[end:], True

changes = []

# 1. admin home: remove Expression Samples card + import
f = p('lib', 'screens', 'home', 'admin_home_screen.dart')
t = read(f)
t, ok = remove_widget_with_title(t, 'Expression Samples')
t2 = re.sub(r"^import\s+'[^']*expression_capture_screen\.dart';\r?\n", '', t, flags=re.M)
if ok or t2 != t:
    write(f, t2); changes.append('admin_home_screen.dart: removed Expression Samples')
else:
    changes.append('admin_home_screen.dart: nothing found (already done?)')

# 2. home: remove Camera test card + import
f = p('lib', 'screens', 'home', 'home_screen.dart')
t = read(f)
n = re.sub(r"^[^\n]*title:\s*'Camera test'[^\n]*\n", '', t, flags=re.M)
n = re.sub(r"^import\s+'webview_test_screen\.dart';\r?\n", '', n, flags=re.M)
if n != t:
    write(f, n); changes.append('home_screen.dart: removed Camera test')
else:
    changes.append('home_screen.dart: nothing found (already done?)')

# 3. dataset name on the Model Management screen
f = p('lib', 'screens', 'admin', 'admin_model_screen.dart')
t = read(f)
old = 'the public "Dynamic Word Level Pakistan Sign Language Dataset" (SignSpeak team, COMSATS Abbottabad, Apache-2.0)'
if old in t:
    write(f, t.replace(old, 'a Pakistan Sign Language word dataset'))
    changes.append('admin_model_screen.dart: dataset credit text replaced')
else:
    changes.append('admin_model_screen.dart: text not found (already done?)')

# 4. server dialog red-screen fix: do not dispose the controller early
f = p('lib', 'screens', 'auth', 'login_screen.dart')
t = read(f)
n, cnt = re.subn(r"^[ \t]*controller\.dispose\(\);\r?\n", '', t, flags=re.M)
if cnt == 1:
    write(f, n); changes.append('login_screen.dart: server dialog fix applied')
else:
    changes.append('login_screen.dart: expected 1 match, found %d - NOT changed' % cnt)

# 5. delete the two screens
for rel in (('lib', 'screens', 'admin', 'expression_capture_screen.dart'),
            ('lib', 'screens', 'home', 'webview_test_screen.dart')):
    if os.path.exists(p(*rel)):
        os.remove(p(*rel)); changes.append('deleted ' + os.path.join(*rel))

print('\n'.join(changes))

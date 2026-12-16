package main

// The admin pages are the only html, so one stylesheet, inlined.
const style = `
:root {
  --bg:#ffffff; --panel:#f6f7f9; --ink:#1f2933; --bright:#0b1f33;
  --muted:#5a6673; --line:#d3d9e0; --accent:#0b3d6b; --gold:#8a6a1f;
  --warn:#8a2f2f;
  --mono:ui-monospace,SFMono-Regular,"SF Mono",Menlo,Consolas,monospace;
}
* { box-sizing:border-box; }
body { margin:0; background:var(--bg); color:var(--ink);
  font:15px/1.65 -apple-system,BlinkMacSystemFont,"Segoe UI",system-ui,sans-serif; }
.wrap { max-width:64rem; margin:0 auto; padding:0 1.75rem 3rem; }

header { padding:2.5rem 0 1.75rem; margin-bottom:2rem;
  border-bottom:3px double var(--accent); }
h1 { font-size:1.95rem; font-weight:700; margin:0; color:var(--accent);
  letter-spacing:-.01em; }
.logo { width:1em; height:1em; vertical-align:-.12em; margin-right:.4rem; }
.logo .cloud { stroke:var(--accent); stroke-width:1.6; }
.logo .clock { stroke:var(--gold); stroke-width:1.6; }

h2 { font-size:.82rem; font-weight:700; color:var(--accent);
  text-transform:uppercase; letter-spacing:.09em;
  margin:2.5rem 0 .9rem; padding-bottom:.45rem;
  border-bottom:1px solid var(--line); }
h3 { font-size:1rem; font-weight:700; color:var(--bright); margin:0 0 .4rem; }
p { margin:0 0 .9rem; }
a { color:var(--accent); text-decoration:underline; text-underline-offset:2px; }
strong { color:var(--bright); font-weight:700; }
code { font-family:var(--mono); font-size:.88em; color:var(--bright);
  background:var(--panel); padding:.05em .3em; border:1px solid var(--line); }
pre { background:var(--panel); border:1px solid var(--line);
  border-left:4px solid var(--accent); padding:.9rem 1.1rem; overflow-x:auto;
  margin:0 0 1.1rem; font:.82rem/1.6 var(--mono); color:var(--bright); }

table { border-collapse:collapse; width:100%; margin:0 0 1.2rem; font-size:.9rem; }
th, td { text-align:left; padding:.55rem .7rem; border:1px solid var(--line); }
th { background:var(--accent); color:#fff; font-weight:700; font-size:.72rem;
  text-transform:uppercase; letter-spacing:.07em; }
tbody tr:nth-child(even) { background:var(--panel); }
td:first-child { font-weight:700; color:var(--bright); white-space:nowrap; }
td:last-child { white-space:nowrap; }
td.fp { font-family:var(--mono); font-size:.76rem; font-weight:400;
  color:var(--muted); }

form { background:var(--panel); border:1px solid var(--line);
  border-left:4px solid var(--gold); padding:1.1rem 1.2rem; }
label { display:block; margin:.7rem 0 .25rem; color:var(--muted); font-size:.72rem;
  text-transform:uppercase; letter-spacing:.07em; font-weight:700; }
label.check { display:flex; align-items:center; gap:.5rem; margin-top:1rem;
  text-transform:none; letter-spacing:0; font-weight:400; font-size:.9rem;
  color:var(--ink); }
label.check input { width:auto; }
input { font:inherit; background:var(--bg); color:var(--ink);
  border:1px solid var(--line); padding:.45rem .55rem; width:100%; max-width:22rem; }
input:focus { outline:2px solid var(--accent); outline-offset:-1px; }
button { font:inherit; margin-top:1.1rem; background:var(--accent); color:#fff;
  border:0; padding:.55rem 1.2rem; cursor:pointer; font-weight:700;
  font-size:.74rem; text-transform:uppercase; letter-spacing:.08em; }
button:hover { background:var(--bright); }

.banner { position:relative; background:var(--panel); border:1px solid var(--line);
  border-left:4px solid var(--gold); padding:1rem 1.2rem; margin:0 0 1.4rem; }
.banner h3 { margin:0 2rem .45rem 0; color:var(--accent); }
.banner .close { position:absolute; top:.5rem; right:.85rem; line-height:1;
  font-size:1.35rem; color:var(--muted); text-decoration:none; }
.banner .close:hover { color:var(--accent); }
.err { border-left-color:var(--warn); }
.err h3 { color:var(--warn); }
.muted { color:var(--muted); font-size:.86rem; }

/* The per row action sits in a table cell, so it must not carry the panel
   styling the add form has. */
form.inline { display:inline; background:none; border:0; padding:0; margin:0 .6rem 0 0; }
button.linkish { font:inherit; font-size:.86rem; margin:0; padding:0; background:none;
  border:0; color:var(--accent); cursor:pointer; font-weight:400;
  text-transform:none; letter-spacing:0; text-decoration:underline;
  text-underline-offset:2px; }
button.linkish:hover { background:none; color:var(--bright); }
button.linkish.danger { color:var(--warn); }
button.linkish.danger:hover { color:#5e1f1f; }
`

// Draws a finished or draft Union Representative Report as a PDF that looks like the paper form.
// Written by hand so the app needs no PDF library. Long answers continue onto more pages.
const REG = [278,278,355,556,556,889,667,191,333,333,389,584,278,333,278,278,556,556,556,556,556,556,556,556,556,556,278,278,584,584,584,556,1015,667,667,722,722,667,611,778,722,278,500,667,556,833,722,778,667,778,722,667,611,722,667,944,667,667,611,278,278,278,469,556,333,556,556,500,556,556,278,556,556,222,222,500,222,833,556,556,556,556,333,500,278,556,500,722,500,500,500,334,260,334,584];
const BOLD = [278,333,474,556,556,889,722,238,333,333,389,584,278,333,278,278,556,556,556,556,556,556,556,556,556,556,333,333,584,584,584,611,975,722,722,722,722,667,611,778,722,278,556,722,611,833,722,778,667,778,722,667,611,722,667,944,667,667,611,333,278,333,584,556,333,556,611,556,611,556,333,611,611,278,278,556,278,889,611,611,611,611,389,556,333,611,556,778,556,556,500,389,280,389,584];
// Characters outside Latin-1 that the PDF's built-in font has, with their code there.
const EXTRA = { "€": 128, "‚": 130, "„": 132, "…": 133, "Š": 138, "Ž": 142, "‘": 145, "’": 146, "“": 147, "”": 148, "•": 149, "–": 150, "—": 151, "™": 153, "š": 154, "ž": 158 };
const WIDE = { 133: 1000, 151: 1000, 153: 1000, 145: 278, 146: 278, 149: 350 };
const bytes = s => [...String(s ?? "").normalize("NFC").replace(/\t/g, "    ")].map(ch => { const c = ch.codePointAt(0); return EXTRA[ch] || ((c >= 32 && c < 127) || (c >= 160 && c < 256) ? c : 63); });
const width = (s, size, bold) => bytes(s).reduce((n, c) => n + ((bold ? BOLD : REG)[c - 32] || WIDE[c] || (c > 191 && c < 223 ? 778 : 611)), 0) * size / 1000;
const esc = s => bytes(s).map(c => c === 40 || c === 41 || c === 92 ? "\\" + String.fromCharCode(c) : c > 126 ? "\\" + c.toString(8).padStart(3, "0") : String.fromCharCode(c)).join("");
function wrap(s, size, max) {
  const out = [];
  for (const para of String(s ?? "").split(/\r?\n/)) {
    let line = "";
    for (let word of para.split(" ")) {
      while (width(word, size) > max) { // one word longer than the line
        if (line) { out.push(line); line = ""; }
        let n = 1; while (n < word.length && width(word.slice(0, n + 1), size) <= max) n++;
        out.push(word.slice(0, n)); word = word.slice(n);
      }
      const next = line ? line + " " + word : word;
      if (line && width(next, size) > max) { out.push(line); line = word; } else line = next;
    }
    out.push(line);
  }
  return out;
}

export async function reportPdf(d, { state, base = "" }) {
  const NAVY = "0.106 0.165 0.361", L = 54, R = 558, pages = []; let ops, y;
  const logos = await Promise.all(["icons/form-kclea.jpg", "icons/form-foplc.jpg"].map(async u => new Uint8Array(await (await fetch(base + u)).arrayBuffer())));
  const page = () => { ops = []; pages.push(ops); y = 740; };
  const need = h => { if (y - h < 62) page(); };
  const put = (s, x, yy, size, { bold, color = "0 0 0", align } = {}) => {
    if (align) x -= width(s, size, bold) / (align === "center" ? 2 : 1);
    ops.push(`BT /${bold ? "B" : "F"} ${size} Tf ${color} rg ${x.toFixed(2)} ${yy.toFixed(2)} Td (${esc(s)}) Tj ET`);
  };
  const rule = (x1, x2, yy, w = 0.75, color = "0.2 0.2 0.2") => ops.push(`${color} RG ${w} w ${x1} ${yy.toFixed(2)} m ${x2} ${yy.toFixed(2)} l S`);
  const head = (t, keep = 40) => { need(26 + keep); y -= 24; put(t, L, y, 12, { bold: true, color: NAVY }); rule(L, R, y - 4, 1, NAVY); y -= 4; };
  // cols: [caption, value, width]
  const line = cols => {
    const cells = cols.map(([, v, w]) => wrap(v, 11, w - 2)), n = Math.max(...cells.map(c => c.length)), h = 22 + n * 14;
    need(h); let x = L;
    cols.forEach(([cap, , w], i) => { cells[i].forEach((t, k) => put(t, x + 1, y - 7 - (n - cells[i].length + k + 1) * 14 + 2, 11)); rule(x, x + w, y - 7 - n * 14 - 2); put(cap, x, y - 7 - n * 14 - 12, 9, { color: "0.27 0.27 0.27" }); x += w + 14; });
    y -= h;
  };
  const choices = groups => {
    need(26); y -= 20; let x = L;
    for (const [q, v, opts] of groups) {
      put(q + ":", x, y, 11, { bold: true }); x += width(q + ":", 11, true) + 7;
      for (const [k, t] of opts) {
        ops.push(`0 0 0 RG 0.9 w ${x.toFixed(2)} ${y - 1} 9.5 9.5 re S`);
        if (v === k) ops.push(`1.5 w ${(x + 2).toFixed(2)} ${y + 1} m ${(x + 7.5).toFixed(2)} ${y + 6.5} l ${(x + 2).toFixed(2)} ${y + 6.5} m ${(x + 7.5).toFixed(2)} ${y + 1} l S`);
        x += 13; put(t, x, y, 11); x += width(t, 11) + 9;
      }
      x += 16;
    }
    y -= 6;
  };
  const block = (title, v) => { head(title); y -= 4; for (const t of wrap((v || "").trimEnd() || "None written.", 11, R - L)) { need(15); y -= 15; put(t, L, y, 11, v ? {} : { color: "0.45 0.45 0.45" }); } y -= 4; };

  page();
  ops.push(`q 61 0 0 61 ${L} 688 cm /L1 Do Q`, `q 61 0 0 61 ${R - 61} 688 cm /L2 Do Q`);
  put("KENT COUNTY LAW ENFORCEMENT ASSOCIATION", 306, 733, 12.5, { bold: true, color: NAVY, align: "center" });
  put("Union Representative Report", 306, 711, 17, { bold: true, color: NAVY, align: "center" });
  put("Confidential union record. Do not share outside the union board.", 306, 696, 9.5, { bold: true, color: "0.65 0.106 0.106", align: "center" });
  y = 696;
  head("Employee");
  line([["Employee", d.employee, 260], ["Badge number", d.badge, 94], ["Phone", d.phone, 122]]);
  line([["Job or assignment", d.job, 216], ["IA number", d.ia_number, 130], ["Grievance number", d.grievance_number, 130]]);
  choices([["Status", d.case_status, [["open", "Open"], ["closed", "Closed"]]]]);
  head("Meeting");
  line([["Date", d.date, 94], ["Begin time", d.begin, 78], ["End time", d.end, 78], ["Location", d.location, 212]]);
  line([["Union Representative", d.rep1, 245], ["Union Representative", d.rep2, 245]]);
  line([["Supervisor present", d.sup1, 158.6], ["Supervisor present", d.sup2, 158.6], ["Supervisor present", d.sup3, 158.6]]);
  const yn = [["yes", "Yes"], ["no", "No"]];
  choices([["Recorded", d.recorded, yn], ["Garrity read", d.garrity, yn], ["Miranda read", d.miranda, yn]]);
  block("Purpose of meeting", d.purpose);
  block("Discipline", d.discipline);
  head("Follow-up");
  const steps = (d.followups || []).filter(f => f.step || f.who || f.due);
  if (steps.length) steps.forEach(f => line([["Next step", f.step, 273], ["Who is handling it", f.who, 122], ["Due date", f.due, 81]]));
  else { y -= 19; put("None written.", L, y, 11, { color: "0.45 0.45 0.45" }); y -= 4; }
  block("Narrative", d.narrative);
  if (d.notes) block("Quick notes", d.notes);

  const enc = new TextEncoder(), parts = [], at = []; let size = 0;
  const add = x => { const b = typeof x === "string" ? enc.encode(x) : x; parts.push(b); size += b.length; };
  const obj = (n, dict, stream) => { at[n] = size; add(`${n} 0 obj\n${dict}\n`); if (stream) { add("stream\n"); add(stream); add("\nendstream\n"); } add("endobj\n"); };
  add("%PDF-1.4\n");
  const P = i => 8 + i * 2;
  obj(1, `<</Type/Catalog/Pages 2 0 R/ViewerPreferences<</DisplayDocTitle true>>>>`);
  obj(2, `<</Type/Pages/Count ${pages.length}/Kids[${pages.map((_, i) => P(i) + " 0 R").join(" ")}]>>`);
  obj(3, `<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding>>`);
  obj(4, `<</Type/Font/Subtype/Type1/BaseFont/Helvetica-Bold/Encoding/WinAnsiEncoding>>`);
  logos.forEach((b, i) => obj(5 + i, `<</Type/XObject/Subtype/Image/Width 300/Height 300/ColorSpace/DeviceRGB/BitsPerComponent 8/Filter/DCTDecode/Length ${b.length}>>`, b));
  obj(7, `<</Title(Union Representative Report)>>`);
  pages.forEach((p, i) => {
    ops = p;
    put([d.employee, d.date].filter(Boolean).join(", ").slice(0, 60), L, 34, 8.5, { color: "0.33 0.33 0.33" });
    put(state, L, 23, 8.5, { color: "0.33 0.33 0.33" });
    put(`Union Representative Report  |  Page ${i + 1} of ${pages.length}`, R, 34, 8.5, { color: "0.33 0.33 0.33", align: "right" });
    const s = enc.encode(p.join("\n"));
    obj(P(i), `<</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]/Contents ${P(i) + 1} 0 R/Resources<</Font<</F 3 0 R/B 4 0 R>>/XObject<</L1 5 0 R/L2 6 0 R>>>>>>`);
    obj(P(i) + 1, `<</Length ${s.length}>>`, s);
  });
  const x = size, count = at.length;
  add(`xref\n0 ${count}\n0000000000 65535 f \n${at.slice(1).map(o => String(o).padStart(10, "0") + " 00000 n \n").join("")}trailer\n<</Size ${count}/Root 1 0 R/Info 7 0 R>>\nstartxref\n${x}\n%%EOF`);
  return new Blob(parts, { type: "application/pdf" });
}

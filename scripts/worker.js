// Keeps one document open and answers requests about it, so that turning a page does not start mutool and parse the
// document again.
//
// Usage: mutool run worker.js <file>
//
// A request is a JSON array, [<id>, <layout>, <password>, <command>, <arguments>...], sent as lines of at most 200 bytes (readline() reads
// at most 255): every line but the last starts with "+", the last with ":". The answer is one line,
// "@<id> ok <result>" or "@<id> error <message>". print() does not flush standard output, so every answer is followed
// by a line of padding longer than the stdio buffer, which pushes the answer out of it. A command that takes a while may
// answer in parts first, "@<id> part <result>". The worker exits at the end of its input.
//
// Searches are asked of a second worker on the same document, so that they do not hold up the pages.
//
// <layout> is [<width>, <height>, <em>] or null. A reflowable document (EPUB, FB2, MOBI) is laid out on pages of
// <width> x <height> points with <em> point text before the command runs, and again whenever the layout changes; its
// page count and every page change with it. Other documents ignore it. null keeps MuPDF's own layout.
//
// <password> unlocks a password-protected document, the first time it is opened; null or "" for none. It comes on
// standard input rather than as an argument, where `ps` would show it. Without the right one, every command fails
// with "this PDF is password-protected" (none given) or "wrong password".
//
// Commands:
//
// <rotation> is how far the view turns every page clockwise, in degrees: 0, 90, 180 or 270 (missing is 0). It turns
// the page as displayed (after the page's own /Rotate), so "info" gives the turned size and content, and "draw",
// "render" and "sheet" draw the page turned, highlights included. Rectangles in page points (<highlights>) are always
// in the unturned page's space: the worker turns them with the page.
//
//   ["info", <page>, <content>, <of>, <rotation>]
//     "<page count> <resolved page> <width> <height> <reflowable>", followed by " <x0> <y0> <x1> <y1>" when <content>
//     is true. <reflowable> is 1 for a reflowable document, else 0. <page> is 1-based and clamped to the document, so
//     a huge number means "the last page". When <of> is a layout ([<width>, <height>, <em>]), <page> is a page of the
//     document as laid out that way, and stands for the page that holds the point of the text it starts at now (see
//     samePoint()). The size is the page's bounds in points after /Rotate, inherited boxes, /CropBox and /UserUnit
//     have been applied. (<x0>, <y0>, <x1>, <y1>) is the rectangle, in points from the page's top-left corner, that
//     holds everything drawn on the page that is not white: text, images and vector graphics alike. It is found by
//     rendering the page small and scanning for non-white pixels, so a white rectangle laid over the whole page does
//     not count as content. A blank page gives the whole page. Width, height and content are of the page turned by
//     <rotation>. In a document that numbers its pages itself (i, ii, 1, 2, ...), a tab and the page's label follow.
//
//   ["draw", <page>, <width>, <height>, <out.png>, <recolor>, <rotation>]
//     Renders a whole page to a PNG of exactly <width> x <height> pixels, stretched to it. In this and in "render" and
//     "sheet", an <out> that ends in ".rgb" is written as bare pixels instead, 3 bytes each, row by row without a
//     header: compressing a PNG takes several times as long as drawing the page.
//
//   ["render", <page>, <scale_x>, <scale_y>, <x>, <y>, <width>, <height>, <out.png>, <highlights>, <recolor>,
//    <rotation>]
//     Renders a rectangle of a page, at a given scale, to a PNG, optionally with highlighted rectangles on top. Only
//     the pixels inside the rectangle are rasterised, so zooming deep into a page costs the same as rendering a
//     window-sized image. <scale_x> and <scale_y> are device pixels per point (equal for a zoomed view, different
//     when a whole page is stretched to a whole number of terminal cells). (<x>, <y>, <width>, <height>) is the
//     rectangle in device pixels, measured from the top-left corner of the page as it is displayed (rotation, crop
//     box and /UserUnit applied, then turned by <rotation>).
//
//     <highlights> is "x0,y0,x1,y1,rrggbb;..." with rectangles in page points in the displayed page's space before
//     <rotation> turns it (this is what Page.search() returns), or "". They are multiplied onto the page, so dark text stays readable. MuPDF
//     before 1.27 cannot draw that (its JavaScript blend groups draw nothing), so there they are laid over the page as
//     a translucent fill instead. The result says which was used: "highlights: multiply" or "highlights: translucent",
//     and is empty without highlights.
//
//     <recolor> recolours the finished image, highlights included: "" leaves it alone, "invert" inverts its brightness
//     but keeps its hues (a dark page with light text, and colours still telling apart), and "tint,<rrggbb>,<rrggbb>"
//     maps black to the first colour and white to the second, the shades in between to the shades between them (a
//     page in the colours of the editor's text and background).
//
//   ["sheet", <width>, <height>, <out.png>, <recolor>, <parts>]
//     Renders several pages into one PNG of <width> x <height> pixels, on grey: two facing pages side by side, say.
//     <parts> is a list of [<page>, <scale_x>, <scale_y>, <dx>, <dy>, <x0>, <y0>, <x1>, <y1>, <highlights>,
//     <rotation>]: page
//     <page> is drawn at that scale with its top-left corner at (<dx>, <dy>) of the image, and only inside the
//     rectangle (<x0>, <y0>)-(<x1>, <y1>) of it, so that a page does not paint over its neighbours. <highlights> and
//     <recolor> are as for "render"; the result is its notes for the first part with highlights.
//
//   ["crop", <in.png>, <x>, <y>, <width>, <height>, <out>, <out_width>, <out_height>]
//     Copies the rectangle (<x>, <y>, <width>, <height>) of the image <in.png>, in its pixels, to the PNG <out>,
//     pixel for pixel, or stretched to <out_width> x <out_height> pixels when those are given. <out> is written as a
//     binary PNM (P6) instead when its name ends in ".pnm". It does not open the document: it cuts a page that was
//     rendered already into the pieces that are not covered by a floating window, for a terminal that cannot show
//     part of an image (iTerm2 inline images), and gives a sixel encoder the pixels of a page at its size on screen.
//
//   ["text", <page>]
//     The text of a page, as a JSON string: a line per line of text and an empty line after each block, in reading
//     order. <page> is 1-based and clamped to the document. Empty for a page without text, such as a scanned one.
//
//   ["links", <page>]
//     The links on a page, as a JSON array in reading order (top to bottom, then left to right), each with "rect": <where
//     it is on the page>, [<x0>, <y0>, <x1>, <y1>] in points from the page's top-left corner. A link to a page of
//     the document is {"text": <text>, "page": <1-based page>}, any other (a web address, an e-mail) is
//     {"text": <text>, "uri": <uri>}. <text> is the text under the link, "" for an image. Links that lead nowhere
//     are left out. <page> is 1-based and clamped to the document.
//
//   ["select", <page>, <x0>, <y0>, <x1>, <y1>]
//     The text from one point of a page to another, in points from its top-left corner, as selecting it with the mouse
//     does: {"text": <text>, "rects": [[<x0>, <y0>, <x1>, <y1>], ...]}, with a rectangle for each piece of a line.
//
//   ["dest", <fragment>]
//     Where the fragment of a link from another document leads in this one ("#page=3&view=Fit",
//     "#nameddest=intro"), as JSON: {"page": <1-based page>, "x": <x>, "y": <y>}, with <x> and <y> as for "links" and
//     either left out when the destination does not say; null when it leads to no page of the document.
//
//   ["search", <needle>, <max hits>, <from>, <direction>]
//     Finds every occurrence of a string in the document, ignoring case, page by page from page <from> on, forward
//     (<direction> 1) or backward (-1), around the end of the document. The hits come in parts, as soon as there are
//     some and then every PART_EVERY ms: each a JSON string of one line per hit, in reading order on their page:
//
//       <page> <hit> <page width> <page height> <x0,y0,x1,y1>;<x0,y0,x1,y1>...\t<text>
//
//     <page> is 1-based. A hit that wraps over several lines has one rectangle per line. Rectangles are in points,
//     measured from the top-left corner of the displayed page: the space "render" draws highlights in. <text> is the
//     line of text that the hit starts on, with its white space collapsed and, on a long line, cut down to the part
//     around the hit ("…" marks a cut); it is empty when that line is not found. The result is "truncated" when there
//     are more than <max hits> hits, else empty. The text of the pages is kept for the next search.
//
//   ["label", <label>]
//     The page (1-based) that the document itself calls <label>, such as "xii", the same ignoring case when none is
//     called exactly that, or 0. A document without page labels has none.
//
//   ["outline"]
//     The bookmarks as a flat JSON array in reading order: {"depth": <0 for the top level>, "page": <1-based page>,
//     "x": <x>, "y": <y>, "title": <title>}, with <x> and <y> as for "links". Entries that do not point at a page of
//     the document are skipped.
var path = scriptArgs[0];

// Longer than any stdio buffer (glibc and macOS use the pipe's block size: 4 KiB to 64 KiB).
var PADDING = new Array(65537).join(" ");
// The longest side of the content scan in pixels: about a point per pixel for a letter-sized page.
var SCAN = 600;
// Lighter pixels count as paper: anti-aliasing leaves a faint grey next to content, scanning noise is darker.
var WHITE = 250;
// The grey between pages that are drawn together, so that white pages do not run into each other.
var GAP = 192;
// Display lists kept, most recent last: drawing a page again (scrolling, zooming) skips interpreting it.
var KEEP = 3;
// How much text, in characters other than spaces, stands for the point of a book that a page starts at: enough to be
// found nowhere else nearby.
var SNIPPET = 100;

// Pages whose text is kept between searches: some 150 KB each for a dense page.
var KEEP_TEXTS = 400;
// How often the hits found so far are handed over, in milliseconds.
var PART_EVERY = 100;

var doc = null;
var kept = [];
var laidOut = "";
// The text of each page as laid out now, as bare() gives it, for the pages read so far.
var bareTexts = [];
// The bounds and the structured text of the pages searched, by page index, and how many there are.
var texts = {};
var textCount = 0;

// The password of the latest request.
var password = null;

function openDocument() {
  if (!doc) {
    var opened = Document.openDocument(path);
    if (opened.needsPassword()) {
      if (!password) {
        throw new Error("this PDF is password-protected");
      }
      // false or 0 for a wrong password, a number saying what it unlocked otherwise
      if (!opened.authenticatePassword(password)) {
        throw new Error("wrong password");
      }
    }
    doc = opened;
  }
  return doc;
}

// Lay the document out as <layout> says, if it is reflowable and was laid out differently.
function layout(size) {
  var d = openDocument();
  if (!size || !d.isReflowable()) {
    return;
  }
  var key = size.join(" ");
  if (key !== laidOut) {
    d.layout(size[0], size[1], size[2]);
    laidOut = key;
    kept = []; // the display lists are of the old pages
    bareTexts = [];
    texts = {};
    textCount = 0;
  }
}

// Whether the document has page labels: MuPDF makes up "1", "2", ... for one without.
var labelled = null;
function hasLabels() {
  if (labelled === null) {
    labelled = false;
    try {
      var labels = openDocument().isPDF() && doc.getTrailer().get("Root").get("PageLabels");
      labelled = !!labels && String(labels) !== "null" && typeof doc.loadPage(0).getLabel === "function";
    } catch (e) {
      labelled = false;
    }
  }
  return labelled;
}

function pageLabelled(label) {
  var count = openDocument().countPages();
  var close = 0;
  for (var i = 0; hasLabels() && i < count; i++) {
    var own = doc.loadPage(i).getLabel();
    if (own === label) {
      return i + 1;
    }
    if (!close && own.toLowerCase() === label.toLowerCase()) {
      close = i + 1;
    }
  }
  return close;
}

// The page (1-based, clamped to the document), its bounds and its display list.
function load(number) {
  var count = openDocument().countPages();
  number = Math.max(1, Math.min(count, number || 1));
  for (var i = 0; i < kept.length; i++) {
    if (kept[i].number === number) {
      var hit = kept.splice(i, 1)[0];
      kept.push(hit);
      return hit;
    }
  }
  var page = doc.loadPage(number - 1);
  // Not page.run(device, ctm): MuPDF 1.23 (Ubuntu 24.04's package) silently draws nothing that way.
  var entry = { number: number, count: count, bounds: page.getBounds(), list: page.toDisplayList() };
  entry.label = hasLabels() ? page.getLabel() : "";
  kept.push(entry);
  if (kept.length > KEEP) {
    kept.shift();
  }
  return entry;
}

// The matrix that turns page <entry> clockwise by <rotation> degrees (0, 90, 180 or 270) with its top-left corner,
// as displayed, at the origin, in points.
function turn(entry, rotation) {
  var bounds = entry.bounds;
  var w = bounds[2] - bounds[0];
  var h = bounds[3] - bounds[1];
  var turned;
  // written out rather than Matrix.rotate(), whose sines and cosines are not exact everywhere
  if (rotation === 90) {
    turned = [0, 1, -1, 0, h, 0];
  } else if (rotation === 180) {
    turned = [-1, 0, 0, -1, w, h];
  } else if (rotation === 270) {
    turned = [0, -1, 1, 0, 0, w];
  } else if (!rotation) {
    turned = [1, 0, 0, 1, 0, 0];
  } else {
    throw new Error("unknown rotation: " + rotation);
  }
  return Matrix.concat(Matrix.translate(-bounds[0], -bounds[1]), turned);
}

// The size of page <entry> turned by <rotation>: [width, height] in points.
function turnedSize(entry, rotation) {
  if (rotation && rotation !== 90 && rotation !== 180 && rotation !== 270) {
    throw new Error("unknown rotation: " + rotation);
  }
  var w = entry.bounds[2] - entry.bounds[0];
  var h = entry.bounds[3] - entry.bounds[1];
  return rotation === 90 || rotation === 270 ? [h, w] : [w, h];
}

function contentBox(entry, width, height, rotation) {
  var scale = Math.min(1, SCAN / Math.max(width, height));
  var pw = Math.max(1, Math.ceil(width * scale));
  var ph = Math.max(1, Math.ceil(height * scale));
  var pixmap = new Pixmap(ColorSpace.DeviceGray, [0, 0, pw, ph], false);
  pixmap.clear(255);
  var device = new DrawDevice(Matrix.identity, pixmap);
  entry.list.run(device, Matrix.concat(turn(entry, rotation), Matrix.scale(scale, scale)));
  device.close();

  function inked(x, y) {
    return pixmap.getSample(x, y, 0) < WHITE;
  }
  function rowInked(y) {
    for (var x = 0; x < pw; x++) {
      if (inked(x, y)) return true;
    }
    return false;
  }
  function columnInked(x, top, bottom) {
    for (var y = top; y <= bottom; y++) {
      if (inked(x, y)) return true;
    }
    return false;
  }

  // Scan inwards from each edge and stop at the first ink, so only the margins are read.
  var top = 0;
  while (top < ph && !rowInked(top)) top++;
  if (top === ph) return [0, 0, width, height];
  var bottom = ph - 1;
  while (bottom > top && !rowInked(bottom)) bottom--;
  var left = 0;
  while (left < pw - 1 && !columnInked(left, top, bottom)) left++;
  var right = pw - 1;
  while (right > left && !columnInked(right, top, bottom)) right--;

  return [left / scale, top / scale, Math.min(width, (right + 1) / scale), Math.min(height, (bottom + 1) / scale)];
}

function info(number, content, rotation) {
  var entry = load(number);
  var size = turnedSize(entry, rotation);
  var width = size[0];
  var height = size[1];
  var reflowable = doc.isReflowable() ? 1 : 0;
  var line = entry.count + " " + entry.number + " " + width + " " + height + " " + reflowable;
  if (content) {
    line += " " + contentBox(entry, width, height, rotation).join(" ");
  }
  return entry.label ? line + "\t" + entry.label.replace(/\s+/g, " ") : line;
}

function rectangle(x0, y0, x1, y1) {
  var p = new Path();
  p.moveTo(x0, y0);
  p.lineTo(x1, y0);
  p.lineTo(x1, y1);
  p.lineTo(x0, y1);
  p.closePath();
  return p;
}

// Blend groups are silently ignored by MuPDF before 1.27, so find out whether they work before relying on them:
// multiplying white by black must give black.
var multiply = null;
function groupsWork() {
  if (multiply === null) {
    var probe = new Pixmap(ColorSpace.DeviceRGB, [0, 0, 4, 4], false);
    probe.clear(255);
    var scratch = new DrawDevice(Matrix.identity, probe);
    scratch.beginGroup([0, 0, 4, 4], ColorSpace.DeviceRGB, true, false, "Multiply", 1);
    scratch.fillPath(rectangle(0, 0, 4, 4), false, Matrix.identity, ColorSpace.DeviceRGB, [0, 0, 0], 1);
    scratch.endGroup();
    scratch.close();
    multiply = probe.getSample(2, 2, 0) < 128;
  }
  return multiply;
}

// Recolour a rendered page as <recolor> says (see "render").
function recolor(pixmap, how) {
  if (how === "invert") {
    pixmap.invertLuminance();
  } else if (how && how.indexOf("tint,") === 0) {
    var colors = how.split(",");
    pixmap.tint(parseInt(colors[1], 16), parseInt(colors[2], 16));
  } else if (how) {
    throw new Error("unknown recolouring: " + how);
  }
}

// Draw page <number> onto <device>, turned by <rotation> with its top-left corner at the origin, then scaled and moved
// by <offset>, with <highlights> on top. Returns the notes "render" answers with.
function drawPage(device, number, scaleX, scaleY, offset, highlights, rotation) {
  var count = openDocument().countPages();
  if (!(number >= 1 && number <= count)) {
    throw new Error("page " + number + " does not exist (the document has " + count + ")");
  }
  var entry = load(number);
  var bounds = entry.bounds;
  var ctm = Matrix.concat(
    Matrix.concat(turn(entry, rotation), Matrix.scale(scaleX, scaleY)),
    Matrix.translate(offset[0], offset[1])
  );
  entry.list.run(device, ctm);

  var notes = "";
  if (highlights) {
    var multiplied = groupsWork();
    notes = "highlights: " + (multiplied ? "multiply" : "translucent");
    highlights.split(";").forEach(function (item) {
      var f = item.split(",");
      var x0 = parseFloat(f[0]) + bounds[0];
      var y0 = parseFloat(f[1]) + bounds[1];
      var x1 = parseFloat(f[2]) + bounds[0];
      var y1 = parseFloat(f[3]) + bounds[1];
      var rgb = parseInt(f[4], 16);
      var color = [((rgb >> 16) & 255) / 255, ((rgb >> 8) & 255) / 255, (rgb & 255) / 255];

      var shape = rectangle(x0, y0, x1, y1);
      if (multiplied) {
        device.beginGroup(Rect.transform([x0, y0, x1, y1], ctm), ColorSpace.DeviceRGB, true, false, "Multiply", 1);
        device.fillPath(shape, false, ctm, ColorSpace.DeviceRGB, color, 1);
        device.endGroup();
      } else {
        device.fillPath(shape, false, ctm, ColorSpace.DeviceRGB, color, 0.45);
      }
    });
  }
  return notes;
}

// Write <pixmap>, <width> x <height> pixels of RGB, to <out>: bare pixels when its name ends in ".rgb", else a PNG.
function save(pixmap, width, height, out) {
  if (!/\.rgb$/.test(out)) {
    pixmap.saveAsPNG(out);
    return;
  }
  // MuPDF writes pixels only behind a header (PAM, PNM), which is cut off here
  var data;
  if (typeof pixmap.asPAM === "function") {
    data = pixmap.asPAM();
  } else {
    pixmap.saveAsPNM(out);
    data = readFile(out);
  }
  var length = data.getLength();
  data.slice(length - width * height * 3, length).save(out);
}

function render(number, scaleX, scaleY, x, y, width, height, out, highlights, how, rotation) {
  var pixmap = new Pixmap(ColorSpace.DeviceRGB, [x, y, x + width, y + height], false);
  pixmap.clear(255);
  var device = new DrawDevice(Matrix.identity, pixmap);
  var notes = drawPage(device, number, scaleX, scaleY, [0, 0], highlights, rotation);
  device.close();
  recolor(pixmap, how);
  save(pixmap, width, height, out);
  return notes;
}

function sheet(width, height, out, how, parts) {
  var pixmap = new Pixmap(ColorSpace.DeviceRGB, [0, 0, width, height], false);
  pixmap.clear(GAP);
  var device = new DrawDevice(Matrix.identity, pixmap);
  var notes = "";
  for (var i = 0; i < parts.length; i++) {
    var p = parts[i];
    var area = rectangle(p[5], p[6], p[7], p[8]);
    device.clipPath(area, false, Matrix.identity);
    device.fillPath(area, false, Matrix.identity, ColorSpace.DeviceRGB, [1, 1, 1], 1); // the paper
    var drawn = drawPage(device, p[0], p[1], p[2], [p[3], p[4]], p[9], p[10]);
    device.popClip();
    notes = notes || drawn;
  }
  device.close();
  recolor(pixmap, how);
  save(pixmap, width, height, out);
  return notes;
}

function crop(file, x, y, width, height, out, outWidth, outHeight) {
  var image = new Image(file);
  var sx = outWidth > 0 ? outWidth / width : 1;
  var sy = outHeight > 0 ? outHeight / height : 1;
  var pixmap = new Pixmap(ColorSpace.DeviceRGB, [0, 0, Math.round(width * sx), Math.round(height * sy)], false);
  pixmap.clear(255);
  var device = new DrawDevice(Matrix.identity, pixmap);
  // an image fills the unit square: scaled to its size in pixels, one image pixel lands on one pixel of the pixmap,
  // or on sx x sy of them; the rectangle's corner lands on the pixmap's
  var w = image.getWidth();
  var h = image.getHeight();
  device.fillImage(image, [w * sx, 0, 0, h * sy, -x * sx, -y * sy], 1);
  device.close();
  if (/\.pnm$/.test(out)) {
    pixmap.saveAsPNM(out);
  } else {
    pixmap.saveAsPNG(out);
  }
  return "";
}

// The text of a page (1-based, clamped to the document), as "text" gives it.
function plainText(number) {
  var count = openDocument().countPages();
  number = Math.max(1, Math.min(count, number || 1));
  var structured = doc.loadPage(number - 1).toStructuredText();
  if (typeof structured.asText === "function") {
    return structured.asText();
  }
  // MuPDF 1.23 (Ubuntu 24.04's package) has no asText(): walk the text the way it prints it
  var out = "";
  structured.walk({
    onChar: function (c) {
      out += c;
    },
    endLine: function () {
      out += "\n";
    },
    endTextBlock: function () {
      out += "\n";
    },
  });
  return out;
}

// The text of page <index> (0-based) without its spaces, line breaks and hyphens, which are all a new layout changes
// about the text: where the lines break, and so where words are hyphenated.
function bare(index) {
  if (bareTexts[index] === undefined) {
    bareTexts[index] = plainText(index + 1).replace(/[\s\-\u00ad\u2010]+/g, "");
  }
  return bareTexts[index];
}

// The page (1-based) of the document laid out as <now> that holds the point of the text that page <number> starts at
// when laid out as <before>. MuPDF can say this itself (bookmarks), but not to scripts, so the start of the page is
// found by its text: the first SNIPPET characters from the top of the page on, looked for on the pages around the one
// that has the same share of the page count, closest first. A page without text (a picture) is found by the text after
// it, and stays in front of it. Where the text is not found, as in a book without any, that page is the answer.
function samePoint(number, before, now) {
  layout(before);
  var of = doc.countPages();
  number = Math.max(1, Math.min(of, number || 1));
  var empty = 0;
  var snippet = "";
  for (var i = number - 1; i < of && snippet.length < SNIPPET; i++) {
    var own = bare(i);
    if (!snippet && !own) {
      empty++;
    }
    snippet += own;
  }
  snippet = snippet.slice(0, SNIPPET);

  layout(now);
  var count = doc.countPages();
  var guess = Math.floor(((number - 1) * count) / of);
  // whether the snippet starts on page p (0-based); it may go on over the pages after it
  function startsOn(p) {
    var own = bare(p);
    var text = own;
    for (var j = p + 1; j < count && text.length < own.length + snippet.length; j++) {
      text += bare(j);
    }
    var at = own ? text.indexOf(snippet) : -1;
    return at >= 0 && at < own.length;
  }
  for (var distance = 0; snippet && distance < count; distance++) {
    var candidates = distance === 0 ? [guess] : [guess + distance, guess - distance];
    for (var c = 0; c < candidates.length; c++) {
      var p = candidates[c];
      if (p >= 0 && p < count && startsOn(p)) {
        while (empty > 0 && p > 0 && !bare(p - 1)) {
          p--;
          empty--;
        }
        return p + 1;
      }
    }
  }
  return guess + 1;
}

// Where in page `target` (0-based) the link `uri` leads, as fractions of the page's width and height from its top-left
// corner: { x, y }, either missing when the link does not say (a link to a whole page, a horizontal or vertical fit).
function destination(target, uri) {
  var where = {};
  var dest = null;
  try {
    dest = doc.resolveLinkDestination(uri);
  } catch (e) {
    return where;
  }
  var bounds = doc.loadPage(target).getBounds();
  var w = bounds[2] - bounds[0];
  var h = bounds[3] - bounds[1];
  if (dest && typeof dest.x === "number" && isFinite(dest.x) && w > 0) {
    where.x = Math.max(0, Math.min(1, (dest.x - bounds[0]) / w));
  }
  if (dest && typeof dest.y === "number" && isFinite(dest.y) && h > 0) {
    where.y = Math.max(0, Math.min(1, (dest.y - bounds[1]) / h));
  }
  return where;
}

// The rectangle <r> of a page with the bounds <bounds>, measured from the page's top-left corner.
function fromCorner(r, bounds) {
  return [r[0] - bounds[0], r[1] - bounds[1], r[2] - bounds[0], r[3] - bounds[1]];
}

function select(number, x0, y0, x1, y1) {
  var count = openDocument().countPages();
  var page = textOf(Math.max(1, Math.min(count, number || 1)) - 1);
  var bounds = page.bounds;
  var from = [x0 + bounds[0], y0 + bounds[1]];
  var to = [x1 + bounds[0], y1 + bounds[1]];
  var rects = page.text.highlight(from, to).map(function (quad) {
    return rect(quad, bounds).split(",").map(Number);
  });
  return JSON.stringify({ text: rects.length > 0 ? String(page.text.copy(from, to) || "") : "", rects: rects });
}

function pageLinks(number) {
  var count = openDocument().countPages();
  number = Math.max(1, Math.min(count, number || 1));
  var page = doc.loadPage(number - 1);
  var found = page.getLinks();
  var structured = null;
  var links = [];
  for (var i = 0; i < found.length; i++) {
    var bounds = found[i].getBounds();
    var uri = found[i].getURI();
    var link = { top: bounds[1], left: bounds[0], rect: fromCorner(bounds, page.getBounds()) };
    if (found[i].isExternal()) {
      link.uri = uri;
    } else {
      var target = -1;
      try {
        target = doc.resolveLink(uri);
      } catch (e) {
        target = -1;
      }
      if (!(target >= 0 && target < count)) {
        continue;
      }
      link.page = target + 1;
      link.at = destination(target, uri);
    }
    structured = structured || page.toStructuredText();
    link.text = String(structured.copy([bounds[0], bounds[1]], [bounds[2], bounds[3]]) || "")
      .replace(/\s+/g, " ")
      .trim();
    links.push(link);
  }
  links.sort(function (a, b) {
    return a.top - b.top || a.left - b.left;
  });
  return JSON.stringify(
    links.map(function (link) {
      if (link.uri !== undefined) {
        return { text: link.text, uri: link.uri, rect: link.rect };
      }
      var out = { text: link.text, page: link.page, rect: link.rect };
      if (link.at.x !== undefined) {
        out.x = link.at.x;
      }
      if (link.at.y !== undefined) {
        out.y = link.at.y;
      }
      return out;
    })
  );
}

function linkDestination(fragment) {
  var count = openDocument().countPages();
  var target = -1;
  try {
    target = doc.resolveLink(String(fragment));
  } catch (e) {
    target = -1;
  }
  if (!(target >= 0 && target < count)) {
    return "null";
  }
  var at = destination(target, String(fragment));
  var out = { page: target + 1 };
  if (at.x !== undefined) {
    out.x = at.x;
  }
  if (at.y !== undefined) {
    out.y = at.y;
  }
  return JSON.stringify(out);
}

// bounding rectangle of a quad, measured from the page's top-left corner
function rect(quad, bounds) {
  var xs = [quad[0], quad[2], quad[4], quad[6]];
  var ys = [quad[1], quad[3], quad[5], quad[7]];
  return [
    Math.min.apply(null, xs) - bounds[0],
    Math.min.apply(null, ys) - bounds[1],
    Math.max.apply(null, xs) - bounds[0],
    Math.max.apply(null, ys) - bounds[1],
  ]
    .map(function (v) {
      return v.toFixed(2);
    })
    .join(",");
}

// characters of context kept before a hit, and in all, when the line it is on is cut down
var BEFORE = 30;
var WIDTH = 80;

// The bounding boxes of the lines of a page's structured text. Only beginLine is walked: a walker that takes every
// character is many times slower.
function linesOf(structured) {
  var lines = [];
  structured.walk({
    beginLine: function (bbox) {
      lines.push({ bbox: bbox });
    },
  });
  return lines;
}

// The text between two points of the page, on one line with its white space collapsed.
function copyText(structured, from, to) {
  return String(structured.copy(from, to) || "")
    .replace(/[\s\u0000-\u001f\u007f]+/g, " ")
    .trim();
}

// Whether the box <b> holds the point <x>, <y>.
function holds(b, x, y) {
  return x >= b[0] && x <= b[2] && y >= b[1] && y <= b[3];
}

// The line that holds the point <x>, <y>: the smallest line whose box holds it, or else the nearest line. <near> is
// the index of the line the previous hit was on, which the next hit is most often on too, or on the line after it.
function lineAt(lines, x, y, near) {
  for (var n = near; n <= near + 1 && n < lines.length; n++) {
    if (n >= 0 && holds(lines[n].bbox, x, y)) {
      return n;
    }
  }
  var best = -1;
  var bestScore = Infinity;
  for (var l = 0; l < lines.length; l++) {
    var b = lines[l].bbox;
    // the distance from the point to the box, 0 inside it, where the area of the box breaks ties
    var dx = Math.max(b[0] - x, 0, x - b[2]);
    var dy = Math.max(b[1] - y, 0, y - b[3]);
    var score = (dx * dx + dy * dy) * 1e9 + (b[2] - b[0]) * (b[3] - b[1]);
    if (score < bestScore) {
      best = l;
      bestScore = score;
    }
  }
  return best;
}

// The text of <line>, cut down to the part around the point <left> on it when the line is long.
function lineText(structured, line, left) {
  var box = line.bbox;
  if (line.text === undefined) {
    var mid = (box[1] + box[3]) / 2;
    line.text = copyText(structured, [box[0] + 0.01, mid], [box[2] - 0.01, mid]);
  }
  var text = line.text;
  if (text.length <= WIDTH) {
    return text;
  }
  // where the hit starts in the line, from where it lies across the line's box
  var width = box[2] - box[0];
  var start = width > 0 ? Math.round(((left - box[0]) / width) * text.length) : 0;
  var from = Math.max(0, Math.min(start - BEFORE, text.length - WIDTH));
  var to = from + WIDTH;
  var part = text.slice(from, to);
  // a cut in a word drops what is left of the word, when the part keeps most of its width
  if (from > 0 && text.charAt(from - 1) !== " ") {
    var space = part.indexOf(" ");
    part = space >= 0 && space < 15 ? part.slice(space + 1) : part;
  }
  if (to < text.length && text.charAt(to) !== " ") {
    var last = part.lastIndexOf(" ");
    part = last >= part.length - 15 ? part.slice(0, last) : part;
  }
  return (from > 0 ? "…" : "") + part.trim() + (to < text.length ? "…" : "");
}

// The bounds and the structured text of page <index> (0-based). The first KEEP_TEXTS pages asked for are kept: a search
// goes through all of them each time, so making room for the latest would never find one again.
function textOf(index) {
  var entry = texts[index];
  if (!entry) {
    var page = doc.loadPage(index);
    entry = { bounds: page.getBounds(), text: page.toStructuredText() };
    if (textCount < KEEP_TEXTS) {
      texts[index] = entry;
      textCount++;
    }
  }
  return entry;
}

function search(id, needle, limit, from, direction) {
  var count = openDocument().countPages();
  var total = 0;
  var found = [];
  var flushed = 0;
  function flush() {
    if (found.length > 0) {
      say(id, "part " + JSON.stringify(found.join("\n")));
      found = [];
      flushed = Date.now();
    }
  }
  limit = limit || 5000;
  from = Math.max(1, Math.min(count, from || 1)) - 1;
  for (var n = 0; needle && n < count; n++) {
    var i = (((from + (direction < 0 ? -n : n)) % count) + count) % count;
    var page = textOf(i);
    var bounds = page.bounds;
    var structured = page.text;
    // Not page.search(needle): it returns nothing at all in MuPDF 1.27.0 and 1.28.0. Searching the page's structured
    // text gives the same hits on every version.
    var hits = structured.search(needle);
    var lines = hits.length > 0 ? linesOf(structured) : [];
    var near = 0;
    for (var h = 0; h < hits.length; h++) {
      if (total >= limit) {
        // only a hit past the limit means the list is incomplete: exactly <max hits> of them is the whole list
        flush();
        return "truncated";
      }
      var rects = hits[h].map(function (quad) {
        return rect(quad, bounds);
      });
      // the line of text that the hit starts on: the one that holds the centre of its first quad
      var text = "";
      var first = hits[h][0];
      if (first) {
        var x = (first[0] + first[2] + first[4] + first[6]) / 4;
        var y = (first[1] + first[3] + first[5] + first[7]) / 4;
        var at = lineAt(lines, x, y, near);
        if (at >= 0) {
          near = at;
          text = lineText(structured, lines[at], Math.min(first[0], first[2], first[4], first[6]));
        }
      }
      found.push(
        i + 1 + " " + h + " " + (bounds[2] - bounds[0]) + " " + (bounds[3] - bounds[1]) + " " + rects.join(";") + "\t" + text
      );
      total++;
    }
    if (Date.now() - flushed >= PART_EVERY) {
      flush(); // between pages, so that a page's hits come together
    }
  }
  flush();
  return "";
}

function outline() {
  var count = openDocument().countPages();
  var entries = [];
  function walk(items, depth) {
    for (var i = 0; i < items.length; i++) {
      var item = items[i];
      var page = -1;
      try {
        page = doc.resolveLink(item.uri);
      } catch (e) {
        page = -1;
      }
      if (page >= 0 && page < count) {
        var at = destination(page, item.uri);
        var title = (item.title || "").replace(/\s+/g, " ").trim();
        entries.push({ depth: depth, page: page + 1, x: at.x, y: at.y, title: title });
      }
      if (item.down) {
        walk(item.down, depth + 1);
      }
    }
  }
  walk(doc.loadOutline() || [], 0);
  return JSON.stringify(entries);
}

function answer(request) {
  if (request[3] === "crop") {
    // needs no document, so it works the same whatever the document's password and layout
    return crop(request[4], request[5], request[6], request[7], request[8], request[9], request[10], request[11]);
  }
  password = request[2];
  var size = request[1];
  request = [request[0]].concat(request.slice(3));
  if (request[1] === "info" && size && Array.isArray(request[4])) {
    // the page is found in the old layout first, which the document most likely still has
    return info(samePoint(request[2], request[4], size), request[3], request[5]);
  }
  layout(size);
  switch (request[1]) {
    case "info":
      return info(request[2], request[3], request[5]);
    case "draw":
      var turned = turnedSize(load(request[2]), request[7]);
      var sx = request[3] / turned[0];
      var sy = request[4] / turned[1];
      return render(request[2], sx, sy, 0, 0, request[3], request[4], request[5], "", request[6], request[7]);
    case "render":
      return render(
        request[2],
        request[3],
        request[4],
        request[5],
        request[6],
        request[7],
        request[8],
        request[9],
        request[10],
        request[11],
        request[12]
      );
    case "sheet":
      return sheet(request[2], request[3], request[4], request[5], request[6]);
    case "text":
      return JSON.stringify(plainText(request[2]));
    case "links":
      return pageLinks(request[2]);
    case "select":
      return select(request[2], request[3], request[4], request[5], request[6]);
    case "dest":
      return linkDestination(request[2]);
    case "search":
      return search(request[0], request[2], request[3], request[4], request[5]);
    case "label":
      return String(pageLabelled(String(request[2])));
    case "outline":
      return outline();
  }
  throw new Error("unknown command: " + request[1]);
}

function say(id, message) {
  print("@" + id + " " + message);
  print(PADDING);
}

var text = "";
for (;;) {
  var line;
  try {
    line = readline();
  } catch (e) {
    break; // the end of the input: Neovim has let go of this worker
  }
  text += line.slice(1);
  if (line.charAt(0) === "+") {
    continue;
  }
  var request = null;
  var reply;
  try {
    request = JSON.parse(text);
    reply = "ok " + answer(request);
  } catch (e) {
    reply = "error " + String((e && e.message) || e).replace(/[\r\n]+/g, " ");
  }
  text = "";
  say(request ? request[0] : 0, reply);
}

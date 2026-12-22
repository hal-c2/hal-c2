// Regenerates packages/qml/HalC2/Bricks/js/lucide.js: the stroke paths of the lucide
// icons the bricks draw, flattened to one SVG path per icon on a 24-unit grid
// so ShellIcon needs a single PathSvg. Add a name to ICONS and run
// `node packages/qml/scripts/gen-icons.mjs` from the repo root; the icon
// data comes from the lucide-react devDependency of this package.
import * as NodeFS from "node:fs";
import * as NodeModule from "node:module";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

const ICONS = [
  "alarm-clock",
  "alarm-clock-off",
  "archive",
  "archive-restore",
  "arrow-down",
  "arrow-right-left",
  "arrow-up",
  "arrow-up-down",
  "bell",
  "bell-off",
  "bookmark",
  "bot",
  "box",
  "brain",
  "chart-no-axes-column",
  "check",
  "chevron-down",
  "chevron-left",
  "chevron-right",
  "chevron-up",
  "chevrons-down-up",
  "chevrons-up-down",
  "circle",
  "circle-alert",
  "circle-arrow-up",
  "circle-check",
  "circle-dashed",
  "circle-dot",
  "circle-x",
  "clock",
  "cloud",
  "cloud-upload",
  "code",
  "columns-2",
  "command",
  "copy",
  "corner-down-right",
  "ellipsis",
  "external-link",
  "eye",
  "file",
  "file-diff",
  "file-text",
  "files",
  "folder",
  "folder-closed",
  "folder-git",
  "folder-git-2",
  "folder-open",
  "folder-plus",
  "folder-tree",
  "git-branch",
  "git-commit-horizontal",
  "git-fork",
  "git-merge",
  "git-pull-request",
  "git-pull-request-arrow",
  "globe",
  "hammer",
  "hash",
  "hourglass",
  "house",
  "image",
  "info",
  "keyboard",
  "layers",
  "layout-grid",
  "link",
  "link-2",
  "list-plus",
  "list-todo",
  "lock",
  "lock-open",
  "mail-open",
  "maximize-2",
  "message-circle",
  "message-square",
  "message-square-plus",
  "message-square-text",
  "minimize-2",
  "minus",
  "monitor",
  "panel-bottom",
  "panel-left",
  "panel-left-close",
  "panel-left-open",
  "panel-right",
  "panel-right-close",
  "paperclip",
  "pause",
  "pen-line",
  "pencil",
  "pencil-ruler",
  "picture-in-picture-2",
  "pin",
  "pin-off",
  "play",
  "plus",
  "power",
  "quote",
  "redo-2",
  "refresh-cw",
  "rotate-ccw",
  "rows-2",
  "search",
  "server",
  "settings",
  "sliders-horizontal",
  "smartphone",
  "sparkles",
  "square",
  "square-check",
  "square-pen",
  "square-split-horizontal",
  "square-split-vertical",
  "star",
  "terminal",
  "trash",
  "timer",
  "undo-2",
  "wrench",
  "x",
  "zap",
  "text-wrap",
  "lightbulb",
  "message-square-warning",
  "triangle-alert",
  "octagon-alert",
  // Project icons (ProjectIconPicker) and the kinds of machine an environment runs on.
  "folder-code",
  "rocket",
  "laptop",
  "package",
  "database",
  "shopping-cart",
  "book",
  "bug",
  "cpu",
  "flask-conical",
  "gamepad-2",
  "music",
  "palette",
  "shield",
  "heart",
  "download",
  // The in-app browser (BrowserPanel) and its Devices view.
  "arrow-left",
  "arrow-right",
  "rotate-cw",
  "volume-2",
  "volume-x",
  "sun",
  "moon",
  "sun-moon",
  "zoom-in",
  "zoom-out",
  "tablet",
  "code-xml",
  "rotate-3d",
  "columns-3",
  "monitor-smartphone",
];

const here = NodePath.dirname(NodeURL.fileURLToPath(import.meta.url));
const require = NodeModule.createRequire(NodePath.join(here, "..", "package.json"));
const iconsDir = NodePath.dirname(require.resolve("lucide-react/dist/esm/icons/x.js"));
const output = NodePath.join(here, "..", "..", "..", "packages/qml/HalC2/Bricks/js/lucide.js");

const num = (value) => Number(value);
const arc = (cx, cy, rx, ry) =>
  `M${cx - rx} ${cy}a${rx} ${ry} 0 1 0 ${2 * rx} 0a${rx} ${ry} 0 1 0 ${-2 * rx} 0`;
const points = (raw, close) => {
  const p = raw.trim().split(/[\s,]+/);
  let d = `M${p[0]} ${p[1]}`;
  for (let i = 2; i < p.length; i += 2) d += `L${p[i]} ${p[i + 1]}`;
  return close ? d + "Z" : d;
};

const toPath = ([tag, a]) => {
  switch (tag) {
    // Each <path> starts at the origin, so a leading relative move is an
    // absolute one; the implicit pairs after it stay relative lines.
    case "path":
      return a.d
        .trim()
        .replace(
          /^m\s*(-?[\d.]+)[\s,]*(-?[\d.]+)\s*(.*)$/,
          (_, x, y, rest) => `M${x} ${y}${/^[-\d.]/.test(rest) ? "l" : ""}${rest}`,
        );
    case "line":
      return `M${a.x1} ${a.y1}L${a.x2} ${a.y2}`;
    case "polyline":
      return points(a.points, false);
    case "polygon":
      return points(a.points, true);
    case "circle":
      return arc(num(a.cx), num(a.cy), num(a.r), num(a.r));
    case "ellipse":
      return arc(num(a.cx), num(a.cy), num(a.rx), num(a.ry));
    case "rect": {
      const x = num(a.x ?? 0);
      const y = num(a.y ?? 0);
      const w = num(a.width);
      const h = num(a.height);
      const r = num(a.rx ?? a.ry ?? 0);
      if (!r) return `M${x} ${y}h${w}v${h}h${-w}Z`;
      return (
        `M${x + r} ${y}h${w - 2 * r}a${r} ${r} 0 0 1 ${r} ${r}v${h - 2 * r}` +
        `a${r} ${r} 0 0 1 ${-r} ${r}h${-(w - 2 * r)}a${r} ${r} 0 0 1 ${-r} ${-r}` +
        `v${-(h - 2 * r)}a${r} ${r} 0 0 1 ${r} ${-r}Z`
      );
    }
    default:
      throw new Error(`unhandled svg element ${tag}`);
  }
};

const paths = {};
for (const name of ICONS) {
  const source = NodeFS.readFileSync(NodePath.join(iconsDir, `${name}.js`), "utf8");
  const match = source.match(/const __iconNode = (\[[\s\S]*?\]);\nconst /);
  if (!match) throw new Error(`no icon node in ${name}`);
  const nodes = new Function(`return ${match[1]}`)();
  paths[name] = nodes.map(toPath).join("");
}

const body = Object.entries(paths)
  .map(([name, d]) => `    "${name}": "${d}"`)
  .join(",\n");

NodeFS.writeFileSync(
  output,
  `.pragma library

// Stroke path data for the lucide icons the bricks draw (ISC, lucide.dev),
// flattened to one SVG path per icon on a 24-unit grid. Generated by
// packages/qml/scripts/gen-icons.mjs; edit the list there, not this file.
var paths = {
${body}
};

function path(name) {
    return paths[name] ?? "";
}
`,
);
console.log(`${ICONS.length} icons -> ${output}`);

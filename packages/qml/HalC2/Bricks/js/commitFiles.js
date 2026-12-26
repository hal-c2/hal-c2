.pragma library

// Which changed files a commit takes, as the list of changes moves under the
// dialog. `excluded` holds the paths the user left out; a new file is in. The
// terminal client has the same rule (apps/tui/src/host/sourceControl.ts).

// What was left out that keeps `file` out: the file under its name or the one
// it was renamed from, or, as the MC lists a folder of very many new files as
// one row (`new/`), the folder it is in or a file in it.
function keptOutBy(file, excluded) {
    const names = [file.path, file.previousPath].filter(name => !!name);
    return excluded.filter(out => names.some(name => name === out || (out.endsWith("/") && name.startsWith(out)) || (name.endsWith("/") && out.startsWith(name))));
}

// A row holding both chosen and left-out files counts as left out.
function isLeftOut(file, excluded) {
    return keptOutBy(file, excluded).length > 0;
}

function chosen(files, excluded) {
    return files.filter(file => !isLeftOut(file, excluded));
}

// What is left out once the listed `path` is taken out, or put back with the
// other rows as they are.
function toggled(files, excluded, path) {
    const file = files.find(candidate => candidate.path === path);
    if (!file) {
        return excluded;
    }
    const keeping = keptOutBy(file, excluded);
    if (keeping.length === 0) {
        return excluded.concat(path);
    }
    const others = files.filter(other => other !== file && isLeftOut(other, excluded)).map(other => other.path);
    const rest = excluded.filter(out => !keeping.includes(out));
    return rest.concat(others.filter(other => !rest.includes(other)));
}

// The paths to commit, or null to commit the tree as the MC finds it. What was
// left out may be off the list now and change again before the MC stages, so
// with anything left out the files are named.
function filePaths(files, excluded) {
    const paths = chosen(files, excluded).map(file => file.path);
    return excluded.length > 0 && paths.length > 0 ? paths : null;
}

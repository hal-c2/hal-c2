.pragma library

// A chart's arithmetic beside its marks, which Ljos.Charts places: whether its
// numbers match, its axis, its labels and its table. Everything here reads the
// chart as data; nothing in it is ever interpreted.

// Whether every series has one number, from zero up, for each label. The MC
// refuses any other chart, but a chart is untrusted data: drawn anyway, a missing
// number would read as zero and a spare one would rescale the rest.
function matched(chart) {
    const count = chart.labels?.length ?? 0;
    const series = chart.series ?? [];
    if (count === 0 || series.length === 0)
        return false;
    for (let s = 0; s < series.length; ++s) {
        const values = series[s]?.values;
        if (values?.length !== count)
            return false;
        for (let i = 0; i < count; ++i) {
            const value = values[i];
            if (typeof value !== "number" || !isFinite(value) || value < 0)
                return false;
        }
    }
    return true;
}

// The largest value of any series.
function peak(chart) {
    let most = 0;
    for (const series of chart.series ?? []) {
        for (let i = 0; i < series.values.length; ++i)
            most = Math.max(most, series.values[i]);
    }
    return most;
}

// An axis tick: 1200 reads 1.2K, so the longest fits beside the plot.
function compact(value) {
    const units = [[1e12, "T"], [1e9, "B"], [1e6, "M"], [1e3, "K"]];
    for (const [size, unit] of units) {
        if (value >= size)
            return String(Math.round(value / size * 10) / 10) + unit;
    }
    return String(Math.round(value * 100) / 100);
}

// Where a line chart's label `i` of `count` sits; 6px in, so a marker fits
// (ChartPlot insets its plot area by the same).
function pointX(i, count, width) {
    return count < 2 ? width / 2 : 6 + i / (count - 1) * (width - 12);
}

// The labels under the plot, as many as fit `each` pixels apart, always from
// the first and a whole number of `every` columns apart, each in a box kept
// inside the plot and said how to sit in it.
function ticks(chart, width, each, every = 1) {
    const count = chart.labels?.length ?? 0;
    if (count === 0 || width <= 0)
        return [];
    const band = width / count;
    for (let step = every; ; step += every) {
        // Alone, a label has the whole plot.
        const room = Math.min(width, step >= count ? width : step === 1 ? Math.max(band, each) : each);
        const out = [];
        let fits = true;
        for (let i = 0; i < count; i += step) {
            const centre = chart.type === "line" ? pointX(i, count, width) : band * i + band / 2;
            const wanted = centre - room / 2;
            const left = Math.max(0, Math.min(width - room, wanted));
            // One pushed in from the edge needs its neighbour further off.
            if (out.length > 0 && left - out[out.length - 1].x < room - 0.01)
                fits = false;
            out.push({
                text: chart.labels[i],
                x: left,
                width: room - 4,
                align: left > wanted ? "left" : left < wanted ? "right" : "center"
            });
        }
        if (fits)
            return out;
    }
}

// The numbers behind the chart as a table's cells, row by row: a head of the
// series' names, then each label and its values.
function cells(chart) {
    const out = [""];
    for (const series of chart.series ?? [])
        out.push(series.name);
    for (let i = 0; i < (chart.labels?.length ?? 0); ++i) {
        out.push(chart.labels[i]);
        for (const series of chart.series)
            out.push(String(series.values[i]));
    }
    return out;
}

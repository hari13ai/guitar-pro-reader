import pathlib
root=pathlib.Path(__file__).parent.parent
cv=(root/'Sources/GPApp/ContentView.swift').read_text()
ds=(root/'Sources/GPApp/DocumentStore.swift').read_text()
tc=(root/'Sources/GPApp/TabCanvasView.swift').read_text()
checks={
 'loop button transport':'"repeat"' in cv and 'loopMetronomeGroup' in cv,
 'range label':'loopStartMeasure + 1' in cv,
 'clear button':'clearLoop()' in cv,
 'toggle preserves range':'selection.measureIndex + 3' not in cv.split('loopMetronomeGroup')[1].split('metronome')[0],
 'drag select':'selectMeasureRange(from: start, to: current)' in tc,
 'loop shading':'Loop shading' in tc,
 'clearLoop store':'func clearLoop()' in ds,
 'L key':'case "l":' in cv,
}
for k,v in checks.items(): print(('PASS' if v else 'FAIL'),k)
assert all(checks.values())

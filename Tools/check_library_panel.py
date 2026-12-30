import pathlib,sys
b=pathlib.Path(__file__).parent.parent/"Sources/GPApp"
store=(b/"LibraryStore.swift").read_text(); view=(b/"LibraryView.swift").read_text()
cv=(b/"ContentView.swift").read_text(); loc=(b/"Localization.swift").read_text()
checks={
 "folder model":"struct LibraryFolder" in store,
 "entry folderID optional":"var folderID: String? = nil" in store,
 "create/rename/delete/move":all(k in store for k in ["createFolder","renameFolder","deleteFolder","moveEntry"]),
 "delete unfiles":"entries[index].folderID = nil" in store,
 "merge preserves folder":"entries[index].folderID = folderID" in store,
 "stacked sections":"inspectorTab" not in cv and "LibraryPanelView(store: store)" in cv and "PluginPanelSection(store: store)" in cv,
 "drag drop import":"onDrop(of: [.fileURL]" in view and "importToLibrary" in view,
 "click open restore":"onTapGesture { store.openLibraryEntry(entry) }" in view,
 "search+filter":"filtered(search: search, filter: filter)" in view,
 "bilingual keys":all(k in loc for k in [".pluginTab",".newFolder",".moveToFolder",".unfiled"]),
}
for k,v in checks.items(): print(("PASS " if v else "FAIL ")+k)
sys.exit(0 if all(checks.values()) else 1)

import pathlib, sys
root = pathlib.Path(__file__).parent.parent
cv = (root/'Sources/GPApp/ContentView.swift').read_text()
fv = (root/'Sources/GPApp/FeedbackViews.swift').read_text()
panels = (root/'Sources/GPApp/Panels.swift').read_text()
loc = (root/'Sources/GPApp/Localization.swift').read_text()
checks = {
 'follow tab case': 'instrument, follow, edit' in cv,
 'follow label+tip': '.followTab' in cv and '.tipTabFollow' in cv,
 'follow content': 'FollowPanel(store: store, live: store.live)' in cv,
 'FollowPanel struct': 'struct FollowPanel' in fv,
 'judging in follow': 'FeedbackPanel(store: store, live: live)' in fv,
 'tolerance in follow': 'judgeTolerance' in fv and 'JudgeTolerance.relaxed' in fv,
 'removed from instrument': 'FeedbackPanel(store: store, live: live)' not in panels,
 'bilingual keys': '.followTab: ("跟弹", "Play Along")' in loc and '.tipTabFollow:' in loc,
}
for k,v in checks.items(): print(('PASS' if v else 'FAIL'), k)
sys.exit(0 if all(checks.values()) else 1)

"""Log every frontmost-app change during a live op (NSWorkspace didActivateApplication), so a focus thief is named.
argv: log_path op. Runs until killed (live_op starts/stops it around the logic-run call). Read-only."""
import sys,time
from AppKit import NSWorkspace,NSWorkspaceDidActivateApplicationNotification,NSWorkspaceApplicationKey
from Foundation import NSObject,NSRunLoop,NSDate
log,op=sys.argv[1],sys.argv[2]
def w(app,why):
    with open(log,'a') as f:f.write(f"{time.strftime('%m-%d %H:%M:%S')} [{op}] {why} pid {app.processIdentifier()} {app.localizedName()} {app.bundleIdentifier()}\n")
class O(NSObject):
    def on_(self,n):w(n.userInfo()[NSWorkspaceApplicationKey],'activated')
o=O.new();ws=NSWorkspace.sharedWorkspace();w(ws.frontmostApplication(),'start front')
ws.notificationCenter().addObserver_selector_name_object_(o,'on:',NSWorkspaceDidActivateApplicationNotification,None)
while True:NSRunLoop.currentRunLoop().runUntilDate_(NSDate.dateWithTimeIntervalSinceNow_(1.))

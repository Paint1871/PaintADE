// Next upcoming Calendar event for the ambient agenda chip, read straight
// from EventKit — the stock macOS source, so no third-party CLI is needed.
// Prints a single line "in X min — Title" (or "HH:MM — Title" for events
// further out) and nothing at all when there is no upcoming event or no
// Calendar access — the caller treats empty output as "hide the chip".
//
// Run: osascript -l JavaScript scripts/agenda-macos.js
ObjC.import('EventKit');
ObjC.import('Foundation');

(function () {
  var EKEntityTypeEvent = 0;
  // EKAuthorizationStatus: 0 notDetermined, 1 restricted, 2 denied,
  // 3 authorized/fullAccess (writeOnly=4 cannot read events back).
  var EKAuthorized = 3;

  var store = $.EKEventStore.alloc.init;
  var status = $.EKEventStore.authorizationStatusForEntityType(EKEntityTypeEvent);

  if (status === 0) {
    // Ask once — TCC attributes the prompt to the host app, and the chip
    // only reaches this path while the agenda setting is enabled.
    var done = false;
    try {
      store.requestFullAccessToEventsWithCompletion(function (granted, error) {
        done = true;
      });
    } catch (e) {
      // macOS < 14 only has the deprecated requestAccessToEntityType API.
      try {
        store.requestAccessToEntityTypeCompletion(EKEntityTypeEvent, function (granted, error) {
          done = true;
        });
      } catch (e2) {
        done = true;
      }
    }
    // The completion fires on a runloop — pump it briefly so a fast
    // allow/deny is reflected in this same probe instead of a poll later.
    var deadline = Date.now() + 4500;
    while (!done && Date.now() < deadline) {
      $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.05));
    }
    status = $.EKEventStore.authorizationStatusForEntityType(EKEntityTypeEvent);
  }
  if (status !== EKAuthorized) {
    return;
  }

  var now = $.NSDate.date;
  var horizon = $.NSDate.dateWithTimeIntervalSinceNow(7 * 86400);
  var pred = store.predicateForEventsWithStartDateEndDateCalendars(now, horizon, null);
  var events = store.eventsMatchingPredicate(pred);
  var nowMs = Date.now();
  var n = events.count;
  for (var i = 0; i < n; i++) {
    var ev = events.objectAtIndex(i);
    if (ObjC.unwrap(ev.isAllDay)) {
      continue;
    }
    var startSec = ev.startDate.timeIntervalSince1970;
    if (ev.endDate.timeIntervalSince1970 * 1000 <= nowMs) {
      continue; // an in-flight event that already ended
    }
    var mins = Math.round((startSec * 1000 - nowMs) / 60000);
    var when;
    if (mins <= 0) {
      when = 'now';
    } else if (mins < 90) {
      when = 'in ' + mins + ' min';
    } else {
      var d = new Date(startSec * 1000);
      when = ('0' + d.getHours()).slice(-2) + ':' + ('0' + d.getMinutes()).slice(-2);
    }
    var title = '';
    try {
      title = ev.title ? ObjC.unwrap(ev.title) : '';
    } catch (e) {
      title = '';
    }
    console.log(when + ' — ' + (title || 'Untitled event'));
    return;
  }
})();

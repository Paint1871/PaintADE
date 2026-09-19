-- Now-playing probe (Music) for PaintADE. Included verbatim into host.rs
-- via include_str! and executed by CI on every macos-14 push — Music.app
-- ships with macOS, so its dictionary always resolves and this file is
-- always compilable. Music keeps artwork as bytes and reports no URL.
--
-- Same invariants as the Spotify probe: `with timeout` bounds wedged
-- AppleEvent replies, `is running` never launches the app, positions
-- coerce `as integer` (locale-safe, and `round` would be sent to the
-- player which does not implement it).
set sep to character id 30
with timeout of 4 seconds
	if application "Music" is running then
		try
			tell application "Music"
				set pState to (player state as text)
				if pState is "playing" or pState is "paused" then
					set tArtist to ""
					set tTitle to ""
					try
						set tArtist to (artist of current track)
						set tTitle to (name of current track)
					end try
					set tPos to 0
					set tDur to 0
					try
						set tPos to ((player position) as integer)
						set tDur to ((duration of current track) as integer)
					end try
					if tTitle is not "" then
						return "Music" & sep & pState & sep & tPos & sep & tDur & sep & tArtist & sep & tTitle & sep & ""
					end if
				end if
			end tell
		end try
	end if
end timeout
return ""

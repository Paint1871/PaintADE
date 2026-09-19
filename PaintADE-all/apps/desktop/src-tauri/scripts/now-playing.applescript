-- Now-playing probe for PaintADE. Included verbatim into host.rs via
-- include_str! and executed by CI on macos-14, so the script in the repo
-- is always the one that compiles on a real Mac.
--
-- `with timeout` bounds a wedged player's AppleEvent replies; the
-- `is running` guard never launches an app that is not already open.
-- Each player block sits in its own `try` so a trackless or wedged
-- Spotify cannot shadow a healthy Music. Positions coerce `as integer`
-- — `round` inside `tell` would be sent to the player, which does not
-- implement it, and integers always parse regardless of the locale's
-- decimal separator ("44,03" on German systems).
set sep to character id 30
with timeout of 4 seconds
	if application "Spotify" is running then
		try
			tell application "Spotify"
				set pState to (player state as text)
				if pState is "playing" or pState is "paused" then
					set tArtist to ""
					set tTitle to ""
					set tArt to ""
					try
						set tArtist to (artist of current track)
						set tTitle to (name of current track)
						set tArt to (artwork url of current track)
					end try
					set tPos to 0
					set tDur to 0
					try
						set tPos to ((player position) as integer)
						set tDur to (((duration of current track) / 1000) as integer)
					end try
					if tTitle is not "" then
						return "Spotify" & sep & pState & sep & tPos & sep & tDur & sep & tArtist & sep & tTitle & sep & tArt
					end if
				end if
			end tell
		end try
	end if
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

-- Now-playing probe (Spotify) for PaintADE. Included verbatim into host.rs
-- via include_str!. `tell application "Spotify"` compiles against the app's
-- own AppleScript dictionary, so this file only compiles on a Mac where
-- Spotify is installed — CI runs it gated on /Applications/Spotify.app,
-- and a missing app simply yields a non-zero exit the host treats as no
-- track (the Music probe runs next).
--
-- `with timeout` bounds a wedged player's AppleEvent replies; the
-- `is running` guard never launches the app. Positions coerce
-- `as integer` — `round` inside `tell` would be sent to the player, which
-- does not implement it, and integers always parse regardless of the
-- locale's decimal separator ("44,03" on German systems).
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
end timeout
return ""

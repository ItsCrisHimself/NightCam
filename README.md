# NightCam

Offline camera for iOS 16 or later. Capture filtered photos, record 1080p or 4K video with sound, or stack a long exposure and save it to Photos.

The preview fills the screen by default. Tap **View Only** to hide the camera controls and **Controls** to bring them back. **Fit** shows the full camera frame, including the edges cropped by **Fill**. Tap **Adjust** for filters, reshaping, and long-exposure settings. Adjust shows one setting at a time: tap a name in the bottom row, then drag its slider. The arrow beside a slider resets it. While Adjust is open, the mode buttons hide so more of the preview stays visible; the zoom slider stays.

Zoom with the slider above the mode buttons (beside the preview when sideways) or by pinching. It shows how far in you are, from 0% (the widest the camera goes, 0.5× on the back) to 100% (the closest), with the matching × value under it. It works on the front and back cameras, in HD and 4K, and while Adjust is open; switching cameras starts back at 1×. Zoom has its own thread, so it answers right away even when 4K keeps the phone busy.

## LiDAR

Switch to **LiDAR** for a live depth view on a supported iPhone. The switch-camera button picks the rear LiDAR scanner or the front TrueDepth (Face ID) camera. Rear LiDAR reaches farther but only measures a coarse grid of points. Front TrueDepth is much denser and works best about 0.5–1.2 m away, so use it for upper-body detail. In **Adjust**, choose **Depth** for a color-coded depth map or **Overlay** to blend it with camera detail. Both are lit like a 3D scan, so shape shows even when everything is about the same distance away, and near objects get a dark outline against what's behind them. **Relief** exaggerates that shading. **Smoothing** evens out sensor noise so the surface doesn't ripple; lower it to keep sharper edges. Depth sensors can't measure skin-level detail, so **Detail** adds fine texture (skin, hair, fabric) from the camera on top of the depth shape. **Color range** sets the color scale: **Auto** stretches the colors across whatever is in view, while 1, 3, or 5 m use a fixed scale. **Fill gaps** reduces flicker by letting the system interpolate readings. If the phone gets hot, NightCam lowers the frame rate to keep the camera running, and tells you if iOS pauses the camera to cool down. The crosshair shows an approximate center distance when the sensor has a return. Tap the red button to record the active view with sound and save the video to Photos. Tap the camera button beside it to save the current view as a photo, even while recording.

The display covers up to about 5 m in favorable conditions. Missing or out-of-range depth stays dark in **Depth** and uncolored in **Overlay**. Move closer and sweep across large objects in sections. This mode records the depth visualization as a video.

In **LiDAR → Adjust**, choose **Lines** for repeating depth contours or **Sweep** for a moving band that follows the detected range of your body. Both show your regular camera image and use depth returns where the app sees a person. Depth is steadied between frames, and contour lines keep a constant on-screen thickness. Set line spacing and thickness, or sweep speed and width, and choose an overlay strength. Pick **Stage Tan** in the filter menu to use it under either effect. These views record to Photos with audio.

For a scary look, choose **X-Ray** or **Red**. Both are drawn from depth alone, without the camera image, so they work in a completely dark room and don't flicker when the camera can't see you. **X-Ray** makes you a glowing ghost: edges and silhouettes shine cold blue-white while surfaces facing the camera stay faint. **Red** lights you from below in blood red, as if a flashlight were under your chin, with near shapes rising out of black. In both, nearer surfaces are brighter and the room fades into darkness. Use **Relief** for stronger shape, **Smoothing** to calm the surface, and **Color range** to cut off what's behind you (try 1 or 3 m to hide the walls). They follow you frame by frame with no trail; turn on **Fill gaps** if they flicker.

## Filters

Open **Adjust** and choose **Anime**, **Anime Negative**, **Neon Ink**, **Soft Portrait**, or a classic preset. **Anime** draws you as an anime character: cel-shaded skin in your own tone, a bold outline around your body, and muscle lines taken from your real shading, over a softer painted background. Set **Line weight**, **Shading**, and **Muscle lines**. Use **Filter strength**, **Saturation**, **Contrast**, **Warmth**, and **Exposure** in the same row. Tuning also works with **Original**. The live preview shows the look applied to saved photos and video.

To keep a look, open the filter menu and tap **Save this filter**, then name it. It saves the filter with all its sliders. Saved filters sit at the top of the filter menu, with a tick on the one in use; tap one to switch to it. Saving under a name you already used replaces that one, and **Delete a saved filter** removes one. Saved filters stay on the phone between launches.

The **Studio** presets add cinematic color and glow (**Night City**), fluorescent color (**Blacklight**), false-color foliage (**Infrared Film**), printed dots and grain (**Risograph**), RGB split and scan lines (**Hologram**), and tinted bloom (**Dreamglass**). The chosen preset’s own controls appear first in the row. Each Studio preset keeps its own settings while NightCam is open.

**Blackout Studio** darkens the room around you. Set **Room visibility** to zero for a black background. **Liquid Chrome** gives you a metallic finish in silver, gold, or blue steel. Both follow people in the frame using on-device Vision. **Paparazzi Flash** adds the look of direct flash and adjustable grain.

**Stage Tan** is for posing. Set **Tan depth**, choose **Golden**, **Bronze**, or **Deep**, and adjust **Definition** and **Sheen** separately. It targets visible skin and enhances the highlights and shadows already in the shot. Try light from the side or above to bring out more definition.

Use **Vascular Detail** under Stage Tan to bring out fine lines already visible on skin. Adjust it separately from **Definition**, which works on broader contours. **Marble Statue** uses the actual pose and shading for a stone finish. Adjust **Stone tone** from ivory to dark marble and set **Relief** and **Veining**.

**Body Oil** adds glossy highlights to visible skin. Set **Gloss** for strength, **Shine spread** for tight or broad highlights, and **Highlight warmth** for a cooler or warmer reflection.

**Bronze Statue** turns your body into cast bronze using your real pose and shading. **Polish** sets how shiny the highlights on the muscle peaks get, **Patina** adds green-blue weathering in the creases, and **Surface detail** keeps or softens fine skin texture. The patina stays pinned to your body as you move.

**Onyx** turns you into polished black stone. **Polish** sets the sharp reflections, **Edge light** traces the edge of each muscle, and **Surface detail** keeps or softens fine texture. **Black Gold** is Onyx with thin gold lines in your muscle separations; **Gold lines** sets how many show.

**Skin Tone** gives your skin a darker complexion while keeping its detail, shadows, and shine. **Depth** sets how dark, **Undertone** goes from warm golden-brown to a cooler deep brown, and **Sheen** keeps highlights bright the way they show on darker skin.

Cinematic grades, each aware of where you are in the frame:

- **Blockbuster**: warm bronzed skin against a cool teal world. Set **Grade**, **Teal**, and **Contrast**.
- **Color Pop**: black and white everywhere except you. Set **Body color**, **Dim background**, and **Contrast**.
- **Spartan**: gritty, high-contrast war-movie film with muted bronzed skin and crushed shadows. Set **Grit**, **Bronze**, and **Grain**.
- **Golden Era**: warm, grainy 1970s film with faded blacks and a red glow around highlights. Set **Fade**, **Warmth**, and **Grain**.
- **Crimson**: the room sinks into red darkness while you're lit hot red-orange. Set **Darkness**, **Heat**, and **Contrast**.

## Clear skin and body hair

In Photo or Video, tap **Adjust**. **Clear skin** evens out redness and clears small red spots such as acne. **Body hair** fades fine dark hair on your body; at 100% it removes it. Both work under any filter, and clones, photos and videos get them too. Your head is left alone, so eyebrows, beard and lips stay. Muscle lines, the belly button and nipples are larger than what these touch, so they stay too. Thin dark tattoo lines and small moles can fade with body hair.

## Waist & Belly

In Photo or Video, tap **Adjust**, raise **Waist & Belly**, and drag the target onto your waist. In **Front / back**, align the sides of your waist with both yellow marks. In **Belly left** or **Belly right**, center your waist on the cross and line up your belly edge with the yellow mark. Use **Target width** and **Target height** to resize it. Anything inside the manual area can move, including a hand or the background. The guide appears in the viewfinder.

**Follow hips** is on by default and moves the target with your hips while using your chosen width, height, strength, and profile. **Front / back** is symmetric. Choose **Belly left** or **Belly right** if you want the effect concentrated toward that side of the preview. Drag the moving cross if you want to shift the target up, down, or sideways. It looks for your whole body, then keeps looking closely around you, so it finds you from across the room, off to either side, and at the edges of the picture. If it misses you for a moment (an arm moving, a turn), the waist stays where you were for about a second, and it only fades if you're gone longer than that. Turn **Follow hips** off to hold the area in place instead. About once a second it also checks the whole picture: if someone clearly bigger than who it's following is there for two checks in a row, it moves to them, since you're the one nearest the camera, not a reflection, a picture or a screen. Turning the waist off and on, or resetting its place or size, makes it look for you afresh.

The effect applies to the live preview and saved media. Set strength to **Off** to turn it off.

## Clone

In Video, stand the phone sideways on a tripod for a wide 16:9 picture. Tap the two-person button next to **Adjust**. After a countdown, NightCam records you for the **Clone length** you chose (15, 30, or 60 seconds) and cuts out just your body. Stand on one side of the frame and pose; it stops by itself. Then walk to the other side: your clone stays where it was recorded and moves the way you did, while you're live next to it. If you step in front of it, you stay in front.

You can place up to five clones. Tap the two-person button again and choose **Add clone**, then stand in a free spot and move: the clones you already placed start over and play while you record, so you can react to them. Only what you record with **Add clone** becomes a clone; when you stand in the frame otherwise, you're just live. Keep clones apart, since overlapping clones don't look right. A newer clone stands in front of an older one.

Press record when you're ready. Recording also counts down (**Clone delay**: 5, 10, or 15 seconds) so you can walk into place, and every clone starts from its beginning when recording starts, in step with each other. Each plays once, so the saved video never jumps back; if you keep recording past its length, it holds its last pose. Before you record, the preview loops each clone, blending its end into its start. It loops most smoothly if you finish the clone in the pose you started with.

The waist edit on each clone is kept from when you recorded it, and on the live you they follow your hips. Any filter is applied once to the whole picture, so you and your clones match. Don't touch the phone or change the lens between recording the clones and recording the video, and keep the lighting the same. The two-person button shows how many clones are placed; tap it to add one, remove the last one, or remove them all. The shutter cancels a countdown, and an unfinished clone is dropped while the others stay.

## Sideways and remote shutter

Turn the phone sideways and the whole app turns with it, even with rotation lock on, so screen mirroring to a TV shows a wide picture. Sideways, the controls sit in a column on the side the phone's bottom is on, like the Camera app. Photos, videos, LiDAR, and long exposures are saved landscape. While sideways, the waist follows your hips and its guide is hidden. Keep the phone still while recording; the picture keeps the way it started.

The volume buttons and a Bluetooth selfie remote work as the shutter, like in the Camera app: press to take a photo, start a recording, or stop it. This needs iOS 17.2 or later.

## Watch on your PC over USB

Run **NightCamViewer.exe** on your Windows PC. It needs Apple Devices or iTunes (Sideloadly already uses them), .NET 10 Desktop Runtime, and the WebView2 Runtime that comes with Windows 11. Plug your iPhone in with a cable and open NightCam. The viewer shows NightCam's live picture with your filter, waist edit, and clones, plus the REC timer and the clone and recording countdowns, big enough to read from across the room. Double-click or press **F11** for full screen, **Esc** to leave it, **T** to keep the window on top, and **I** to show the picture size and frame rate. NightCam's messages (a clone placed, the phone getting hot) show at the bottom of the viewer too. If the viewer or the cable falls behind for a moment, the phone drops the late frames and the viewer asks it for a fresh full picture, so it carries on right away instead of freezing for a second or two. That needs NightCam Viewer 2.1 and NightCam 4.4 or later.

While connected, NightCam Viewer 2.2 and NightCam 4.5 or later keep a lag log on the PC, one line a second, in `%LOCALAPPDATA%\NightCamViewer\logs`. It has numbers only: frames the phone's camera delivered and dropped, how long body tracking, the cutout, drawing and the screen took, the stream's frames and keyframes, the phone's temperature state and memory, and what arrived at and was drawn on the PC. From NightCam 4.7 it also notes, as numbers, where the waist edit is, how strong and how big it is, how many people body tracking sees, and how tall you are in the picture. No pictures. Logs older than two weeks are deleted.

The picture is sent at the camera's full size as H.264 from the phone's hardware encoder and decoded by the PC's graphics card, so 4K stays smooth even on a USB 2 cable. In Video, tap **HD** next to **Fit** to switch to **4K**: the camera, the saved video, and the viewer all go to 3840 × 2160. Switching restarts the camera, which removes placed clones. Video stays at 30 fps; in dim light the picture gets grainier instead of slower. While recording or connected to the viewer, each frame is drawn once, in the background, and shared by the screen, the saved video, and the viewer. If the phone can't draw every 4K frame in time (heavy filters, Clear skin and Body hair), it skips frames instead of slowing down zoom, buttons, and settings. When you're not recording or connected to the viewer, the phone's own preview is worked on at 1080p, so 4K feels as quick as HD until it's needed. Clones are kept at 1080p and scaled up in a 4K picture, so recording and playing them doesn't slow the camera. 4K makes the phone work harder, so it can get warm sooner. If it gets hot, NightCam tells you and slows to 24 fps (15 fps just before iOS would turn the camera off). It stays slowed for at least 20 seconds, so a phone right at the limit doesn't switch back and forth. In 4K, a hot phone also shows the live picture on the phone and the viewer in HD until it cools, because drawing every 4K frame is what made a hot phone stutter; recordings stay 4K.

The picture only travels through the cable. NightCam listens on the phone's own internal address, which Wi-Fi and the internet can't reach, and the viewer only connects to phones plugged in by USB. The viewer doesn't accept any connections, and its screen is built in, so it loads nothing from the internet. It shows NightCam only, not the rest of your phone.

## If NightCam closes unexpectedly

On the next launch, a banner says what NightCam was doing when it closed and, when available, the system's reason. Tap × to dismiss it. This stays on the phone.

## Build from Windows

1. Create an empty **public** GitHub repository named `NightCam`. Leave the README, `.gitignore`, and license options unchecked. [Create the repository](https://github.com/new)
2. Open PowerShell in this project folder and run the following. Paste the new repository’s HTTPS URL when prompted and sign in if Git asks.

   ```powershell
   git remote add origin (Read-Host 'Paste the HTTPS URL of your new GitHub repo')
   git push -u origin main
   ```

3. Open **Actions → Build NightCam** in your GitHub repo. When the run turns green, download the **NightCam** artifact and extract `NightCam.ipa`. Builds from `main` also publish `NightCam.ipa` under **Releases** as `v<version>`, which can be downloaded without signing in. To build again, push a change or choose **Run workflow**.

## Install on your iPhone

1. Install Sideloadly and the **web versions** of iTunes and iCloud for Windows from its download page. If your existing iTunes came from the Microsoft Store, use the web installer instead. A free Apple Account works. [Sideloadly downloads](https://sideloadly.io/#download)
2. Connect your unlocked iPhone by USB and tap **Trust**. Open Sideloadly, load `NightCam.ipa`, enter your Apple Account, enable automatic refresh, and click **Start**.
3. If prompted, turn on **Settings → Privacy & Security → Developer Mode**, restart, and confirm. If iOS shows **Untrusted Developer**, trust your Apple Account under **Settings → General → VPN & Device Management**. [Apple Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)

Free signing lasts seven days. Sideloadly can refresh automatically while the PC is on and the phone is reachable over USB or configured Wi-Fi sync. You can also reinstall the same IPA with the same account. [Sideloadly FAQ](https://sideloadly.io/faq)

## Long Exposure

Set the phone on a tripod, choose 5–60 seconds, then press the shutter. **Light** averages frames in linear RGB to reduce noise. **Trails** keeps the brightest pixels across frames. Each frame uses the active lens’s maximum exposure duration and ISO. The JPEG uses the complete video frame, up to 4K where supported. **∞ Focus** locks the farthest position exposed by the lens, which can vary by camera.

#pragma once
#ifdef __cplusplus
extern "C" {
#endif

// Open, read and close each handle on its own COM-initialized-by-open thread.
// No cross-thread calls. Closing discards queued media immediately.
void *video_open(int maxWidth, int maxHeight, int fps, int kbps, char *error, int cap);
// One Annex B access unit, 0 while waiting or -1 on error. Paced internally.
int video_read(void *handle, unsigned char *dst, int capacity, int requestKeyframe, int drawCursor, int nudge);
const char *video_error(void *handle);
const char *video_info(void *handle);
// Wall time per completed frame, in milliseconds. -1 if unavailable.
void video_timing(void *handle, double *prepare, double *encode);
void video_close(void *handle);

void *audio_open(char *error, int cap);
// Nonblocking. Produces up to frames pairs of 48 kHz signed 16-bit stereo PCM.
// Returns the number of frames, 0 when empty or -1 on endpoint failure.
int audio_read(void *handle, short *dest, int frames);
void audio_close(void *handle);

// Low-latency WASAPI 48 kHz stereo 16-bit PCM renderer for Windows viewer mode.
void *audio_out_open(char *error, int cap);
void audio_out_write(void *handle, const short *pcm, int frames, float volume);
void audio_out_close(void *handle);

// Hardware/software H.264 decoder + D3D11 SwapChain presenter for Windows viewer mode.
void *viewer_open(unsigned long long hwnd, char *error, int cap);
void viewer_resize(void *handle, int width, int height);
int viewer_decode(void *handle, const unsigned char *annexB, int length, int fillMode, int *outWidth, int *outHeight);
const char *viewer_error(void *handle);
void viewer_close(void *handle);

#ifdef __cplusplus
}
#endif

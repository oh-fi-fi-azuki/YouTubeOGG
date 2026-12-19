#ifndef ENCODER_SHIM_H
#define ENCODER_SHIM_H
// fmt: 1=OGG Vorbis, 2=Opus, 4=MP3. PCM is interleaved signed 16-bit.
// Returns 0 on success.
int ytogg_encode_pcm(const char *pcmPath, int sampleRate, int channels, int fmt, const char *outPath);
#endif

#include "EncoderShim.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vorbis/vorbisenc.h>
#include <opus/opusenc.h>
#include <lame/lame.h>

static int encode_vorbis(FILE *in, int rate, int ch, const char *outPath) {
    FILE *out = fopen(outPath, "wb");
    if (!out) return 1;
    vorbis_info vi; vorbis_info_init(&vi);
    if (vorbis_encode_init_vbr(&vi, ch, rate, 0.5f)) { fclose(out); return 2; }
    vorbis_comment vc; vorbis_comment_init(&vc);
    vorbis_dsp_state vd; vorbis_block vb;
    vorbis_analysis_init(&vd, &vi);
    vorbis_block_init(&vd, &vb);
    ogg_stream_state os; ogg_stream_init(&os, 12345);
    ogg_packet header, header_comm, header_code;
    vorbis_analysis_headerout(&vd, &vc, &header, &header_comm, &header_code);
    ogg_stream_packetin(&os, &header);
    ogg_stream_packetin(&os, &header_comm);
    ogg_stream_packetin(&os, &header_code);
    ogg_page og;
    while (ogg_stream_flush(&os, &og)) {
        fwrite(og.header, 1, og.header_len, out);
        fwrite(og.body, 1, og.body_len, out);
    }
    short buf[4096 * 2];
    int eos = 0;
    while (!eos) {
        size_t frames = fread(buf, sizeof(short) * ch, 4096, in);
        if (frames == 0) {
            vorbis_analysis_wrote(&vd, 0);
        } else {
            float **buffer = vorbis_analysis_buffer(&vd, (int)frames);
            for (size_t i = 0; i < frames; i++)
                for (int c = 0; c < ch; c++)
                    buffer[c][i] = buf[i * ch + c] / 32768.0f;
            vorbis_analysis_wrote(&vd, (int)frames);
        }
        while (vorbis_analysis_blockout(&vd, &vb) == 1) {
            vorbis_analysis(&vb, NULL);
            vorbis_bitrate_addblock(&vb);
            ogg_packet op;
            while (vorbis_bitrate_flushpacket(&vd, &op)) {
                ogg_stream_packetin(&os, &op);
                while (!eos) {
                    int result = ogg_stream_pageout(&os, &og);
                    if (result == 0) break;
                    fwrite(og.header, 1, og.header_len, out);
                    fwrite(og.body, 1, og.body_len, out);
                    if (ogg_page_eos(&og)) eos = 1;
                }
            }
        }
        if (frames == 0 && !eos) {
            // flush remaining
            while (ogg_stream_flush(&os, &og)) {
                fwrite(og.header, 1, og.header_len, out);
                fwrite(og.body, 1, og.body_len, out);
                if (ogg_page_eos(&og)) eos = 1;
            }
            if (!eos) break;
        }
    }
    ogg_stream_clear(&os);
    vorbis_block_clear(&vb);
    vorbis_dsp_clear(&vd);
    vorbis_comment_clear(&vc);
    vorbis_info_clear(&vi);
    fclose(out);
    return 0;
}

static int encode_opus(FILE *in, int rate, int ch, const char *outPath) {
    // libopusenc requires 48kHz input for best results; caller resamples.
    int err = 0;
    OggOpusComments *comments = ope_comments_create();
    OggOpusEnc *enc = ope_encoder_create_file(outPath, comments, rate, ch, ch > 1 ? 1 : 0, &err);
    if (!enc) { ope_comments_destroy(comments); return 1; }
    ope_encoder_ctl(enc, OPUS_SET_BITRATE(128000));
    short buf[4096 * 2];
    size_t frames;
    while ((frames = fread(buf, sizeof(short) * ch, 4096, in)) > 0) {
        if (ope_encoder_write(enc, buf, (int)frames) != OPE_OK) { ope_encoder_destroy(enc); ope_comments_destroy(comments); return 2; }
    }
    int rc = ope_encoder_drain(enc);
    ope_encoder_destroy(enc);
    ope_comments_destroy(comments);
    return rc == OPE_OK ? 0 : 3;
}

static int encode_mp3(FILE *in, int rate, int ch, const char *outPath) {
    FILE *out = fopen(outPath, "wb");
    if (!out) return 1;
    lame_t lame = lame_init();
    lame_set_in_samplerate(lame, rate);
    lame_set_num_channels(lame, ch);
    lame_set_brate(lame, 192);
    lame_set_quality(lame, 2);
    if (lame_init_params(lame) < 0) { fclose(out); return 2; }
    short buf[4096 * 2];
    unsigned char mp3buf[16384];
    size_t frames;
    while ((frames = fread(buf, sizeof(short) * ch, 4096, in)) > 0) {
        int n;
        if (ch == 2) n = lame_encode_buffer_interleaved(lame, buf, (int)frames, mp3buf, sizeof(mp3buf));
        else n = lame_encode_buffer(lame, buf, buf, (int)frames, mp3buf, sizeof(mp3buf));
        if (n > 0) fwrite(mp3buf, 1, n, out);
    }
    int n = lame_encode_flush(lame, mp3buf, sizeof(mp3buf));
    if (n > 0) fwrite(mp3buf, 1, n, out);
    lame_close(lame);
    fclose(out);
    return 0;
}

int ytogg_encode_pcm(const char *pcmPath, int sampleRate, int channels, int fmt, const char *outPath) {
    FILE *in = fopen(pcmPath, "rb");
    if (!in) return 1;
    int rc;
    if (fmt == 1) rc = encode_vorbis(in, sampleRate, channels, outPath);
    else if (fmt == 2) rc = encode_opus(in, sampleRate, channels, outPath);
    else if (fmt == 4) rc = encode_mp3(in, sampleRate, channels, outPath);
    else rc = 9;
    fclose(in);
    return rc;
}

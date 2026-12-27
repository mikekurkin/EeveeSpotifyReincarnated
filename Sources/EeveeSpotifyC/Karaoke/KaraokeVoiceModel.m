// the downloaded voice models: two seconds of a song in, its vocals out, through Core ML. each model is the network's
// spectral core only, so the STFT around it is done here, as its reference implementation does it.
//
// - the Mel-Band RoFormer (KimberleyJensen's vocal checkpoint, MIT) and its light version: n_fft 2048, hop 441, a
//   periodic Hann window, centred with reflect padding, so two seconds make 201 frames of 1025 bins. `spectrum` and
//   `vocals_spectrum` are [1, 2050, 201, 2]: axis 1 is bin-major with the two channels interleaved, the last axis real
//   then imaginary.
// - SCNet (MIT): n_fft 4096, hop 1024, no window, scaled by 1/64, the two seconds followed by 888 frames of silence, and
//   each window brought to a standard deviation of 1. `spectrum` is [1, 4098, 88, 2] in the same layout, and
//   `stems_spectrum` has the vocals', the drums' and the bass's one after the other; only the vocals' are read.
//
// which of the two a model is, is read from the name of its output.
//
// two copies of the model can stand behind one separator: the processor's, which it is made with, and the Neural
// Engine's, handed over once it is loaded and warm, which then takes every window. a window that copy fails is done
// again on the processor's, and the copy is not used again.
//
// from Vitrine's SGSingSeparator (README.md).
#import <Accelerate/Accelerate.h>
#import <CoreML/CoreML.h>
#import <os/lock.h>
#import "EeveeKaraoke.h"

static NSString *const kInput = @"spectrum";
enum {
    kFFT = 2048,
    kMostFFT = 4096,
    kTogether = 8,                        // frames whose bins go to or from the model's layout in one pass: a bin's frames lie side by side there
    kMostPadded = 87 * 1024 + kMostFFT,   // the samples the longest STFT covers, with half an FFT on each side
};
_Static_assert(kMostPadded >= kKaraokeWindowFrames + kFFT, "both STFTs fit");

// the STFT around a model, as its network was trained on, and what it answers.
typedef struct {
    int fft, hop;
    int frames;        // they cover (frames - 1) * hop samples, the window and silence after it
    bool hann;         // a periodic Hann window, or none
    float scale;       // on the spectrum, undone on the way out
    bool levelled;     // each window is brought to a standard deviation of 1, undone on the way out
    int stems;         // the vocals come first
    NSString *__unsafe_unretained output;
} Format;
static const Format kRoFormer = {kFFT, 441, kKaraokeWindowFrames / 441 + 1, true, 1, false, 1, @"vocals_spectrum"};
static const Format kSCNet = {kMostFFT, 1024, 88, false, 1.0f / 64, true, 3, @"stems_spectrum"};

static const Format *formatOf(MLModel *model) {
    return model.modelDescription.outputDescriptionsByName[kSCNet.output] ? &kSCNet : &kRoFormer;
}

static int rowsOf(const Format *format) {
    return 2 * (format->fft / 2 + 1);   // a bin's two channels
}

static size_t floatsOf(const Format *format) {
    return (size_t)rowsOf(format) * format->frames * 2;
}

// where bin `bin` of channel `channel` at STFT frame `frame` starts in the model's layout, its imaginary part next.
static inline size_t at(const Format *format, int bin, int channel, int frame) {
    return ((size_t)(2 * bin + channel) * format->frames + frame) * 2;
}

static NSError *errorOf(NSString *text) {
    return [NSError errorWithDomain:@"EeveeKaraoke" code:1 userInfo:@{NSLocalizedDescriptionKey: text}];
}

static MLMultiArray *inputOver(float *spectrum, const Format *format, NSError **error) {
    return [[MLMultiArray alloc] initWithDataPointer:spectrum shape:@[@1, @(rowsOf(format)), @(format->frames), @2]
                                            dataType:MLMultiArrayDataTypeFloat32
                                             strides:@[@(floatsOf(format)), @(format->frames * 2), @2, @1]
                                         deallocator:nil error:error];
}

// the vocals' part of the model's output into `into`, by its strides, whatever they are and whether it is float32 or 16.
API_AVAILABLE(ios(16.0), macos(13.0))
static BOOL readOutput(MLMultiArray *array, const Format *format, float *into) {
    NSArray<NSNumber *> *shape = array.shape, *strides = array.strides;
    int rows = rowsOf(format), frames = format->frames;
    if (shape.count != 4 || shape[1].intValue != rows * format->stems || shape[2].intValue != frames || shape[3].intValue != 2) return NO;
    MLMultiArrayDataType type = array.dataType;
    if (type != MLMultiArrayDataTypeFloat32 && type != MLMultiArrayDataTypeFloat16) return NO;
    NSInteger s1 = strides[1].integerValue, s2 = strides[2].integerValue, s3 = strides[3].integerValue;
    size_t floats = floatsOf(format);
    __block BOOL ok = YES;
    [array getBytesWithHandler:^(const void *bytes, NSInteger size) {
        NSInteger elementSize = type == MLMultiArrayDataTypeFloat32 ? 4 : 2;
        if (((rows - 1) * s1 + (frames - 1) * s2 + s3) * elementSize >= size) {
            ok = NO;
            return;
        }
        if (s3 == 1 && s2 == 2 && s1 == frames * 2) {
            if (type == MLMultiArrayDataTypeFloat32) {
                memcpy(into, bytes, floats * sizeof(float));
                return;
            }
            vImage_Buffer from = {(void *)bytes, 1, floats, floats * sizeof(uint16_t)}, to = {into, 1, floats, floats * sizeof(float)};
            if (vImageConvert_Planar16FtoPlanarF(&from, &to, kvImageNoFlags) == kvImageNoError) return;
        }
        for (NSInteger row = 0; row < rows; row++) {
            for (NSInteger frame = 0; frame < frames; frame++) {
                for (NSInteger part = 0; part < 2; part++) {
                    NSInteger index = row * s1 + frame * s2 + part * s3;
                    into[(row * frames + frame) * 2 + part] = type == MLMultiArrayDataTypeFloat32 ? ((const float *)bytes)[index] : (float)((const _Float16 *)bytes)[index];
                }
            }
        }
    }];
    return ok;
}

API_AVAILABLE(ios(16.0), macos(13.0))
static BOOL predict(MLModel *model, const Format *format, MLDictionaryFeatureProvider *features, float *into, NSError **error) {
    NSError *failed = nil;
    id<MLFeatureProvider> result = [model predictionFromFeatures:features error:&failed];
    MLMultiArray *output = [result featureValueForName:format->output].multiArrayValue;
    if (output && readOutput(output, format, into)) return YES;
    if (error) *error = failed ?: errorOf(@"The model answered in a shape karaoke does not read");
    return NO;
}

@implementation EeveeKaraokeVoiceModel {
    MLModel *_model;
    os_unfair_lock _lock;           // the faster copy
    MLModel *_fast;
    BOOL _fastFailed;
    MLMultiArray *_input;
    const Format *_format;
    int _half;                      // half the FFT, also the padding on each side
    float _level;                   // the last window's standard deviation, 1 for a model that takes the sound as it is
    vDSP_DFT_Setup _forward, _inverse;
    float _window[kMostFFT], _frame[kMostFFT];
    float _envelope[kKaraokeWindowFrames];   // 1 / the squared window's overlap-add, per output frame
    float _padded[kMostPadded], _sum[kMostPadded];
    float _real[kMostFFT / 2], _imag[kMostFFT / 2];
    float _reals[kTogether][kMostFFT / 2], _imags[kTogether][kMostFFT / 2];   // a pass's bins
    float *_spectrum, *_answer;
}

- (instancetype)initWithModel:(MLModel *)model {
    if (!(self = [super init])) return nil;
    _model = model;
    _lock = OS_UNFAIR_LOCK_INIT;
    _format = formatOf(model);
    int fft = _format->fft;
    _half = fft / 2;
    _level = 1;
    _forward = vDSP_DFT_zrop_CreateSetup(NULL, fft, vDSP_DFT_FORWARD);
    _inverse = vDSP_DFT_zrop_CreateSetup(_forward, fft, vDSP_DFT_INVERSE);
    _spectrum = calloc(floatsOf(_format), sizeof(float));
    _answer = calloc(floatsOf(_format), sizeof(float));
    if (!_forward || !_inverse || !_spectrum || !_answer) return nil;
    // torch.hann_window's default, periodic: the denominator is N, not N - 1.
    for (int n = 0; n < fft; n++) _window[n] = _format->hann ? 0.5f * (1 - cosf(2 * (float)M_PI * n / fft)) : 1;
    vDSP_vsq(_window, 1, _frame, 1, fft);
    for (int t = 0; t < _format->frames; t++) vDSP_vadd(_sum + t * _format->hop, 1, _frame, 1, _sum + t * _format->hop, 1, fft);
    for (int i = 0; i < kKaraokeWindowFrames; i++) _envelope[i] = 1 / _sum[i + _half];
    if (!(_input = inputOver(_spectrum, _format, nil))) return nil;
    return self;
}

- (void)dealloc {
    if (_inverse) vDSP_DFT_DestroySetup(_inverse);
    if (_forward) vDSP_DFT_DestroySetup(_forward);
    free(_spectrum);
    free(_answer);
}

- (int)contextFrames {
    return 0;
}

- (void)setFastModel:(MLModel *)model {
    os_unfair_lock_lock(&_lock);
    _fast = model;
    _fastFailed = NO;
    os_unfair_lock_unlock(&_lock);
}

- (BOOL)fastFailed {
    os_unfair_lock_lock(&_lock);
    BOOL failed = _fastFailed;
    os_unfair_lock_unlock(&_lock);
    return failed;
}

#pragma mark - the STFT

- (void)analyzeChannel:(const float *)samples channel:(int)channel {
    // reflect padding, the edge sample itself not repeated (torch's "reflect").
    int covered = (_format->frames - 1) * _format->hop;
    float *start = _padded + _half, *last = start + covered - 1;
    memcpy(start, samples, kKaraokeWindowFrames * sizeof(float));
    memset(start + kKaraokeWindowFrames, 0, (covered - kKaraokeWindowFrames) * sizeof(float));
    for (int i = 1; i <= _half; i++) {
        start[-i] = start[i];
        last[i] = last[-i];
    }
    DSPSplitComplex split = {_real, _imag};
    float scale = 0.5f * _format->scale / _level;
    for (int first = 0; first < _format->frames; first += kTogether) {
        int count = MIN(kTogether, _format->frames - first);
        for (int j = 0; j < count; j++) {
            vDSP_vmul(_padded + (first + j) * _format->hop, 1, _window, 1, _frame, 1, _format->fft);
            vDSP_ctoz((const DSPComplex *)_frame, 2, &split, 1, _half);
            vDSP_DFT_Execute(_forward, _real, _imag, _reals[j], _imags[j]);
        }
        // vDSP's real transform comes out twice the DFT, with the Nyquist bin's real part where the DC bin's imaginary
        // part would be.
        float *dc = _spectrum + at(_format, 0, channel, first), *nyquist = _spectrum + at(_format, _half, channel, first);
        for (int j = 0; j < count; j++) {
            dc[2 * j] = _reals[j][0] * scale;
            nyquist[2 * j] = _imags[j][0] * scale;
            dc[2 * j + 1] = nyquist[2 * j + 1] = 0;
        }
        for (int k = 1; k < _half; k++) {
            float *bin = _spectrum + at(_format, k, channel, first);
            for (int j = 0; j < count; j++) {
                bin[2 * j] = _reals[j][k] * scale;
                bin[2 * j + 1] = _imags[j][k] * scale;
            }
        }
    }
}

- (void)analyzeLeft:(const float *)left right:(const float *)right {
    if (_format->levelled) {
        float half = 0.5f, mean, loud[2];
        vDSP_vasm(left, 1, right, 1, &half, _sum, 1, kKaraokeWindowFrames);
        vDSP_normalize(_sum, 1, NULL, 1, &mean, &_level, kKaraokeWindowFrames);
        // channels that cancel out leave no middle to go by: a twentieth of the louder one's, or the model's half precision overflows.
        vDSP_rmsqv(left, 1, &loud[0], kKaraokeWindowFrames);
        vDSP_rmsqv(right, 1, &loud[1], kKaraokeWindowFrames);
        _level = fmaxf(_level, 0.05f * fmaxf(loud[0], loud[1])) + 1e-8f;
    }
    [self analyzeChannel:left channel:0];
    [self analyzeChannel:right channel:1];
}

- (void)synthesizeChannel:(int)channel into:(float *)samples {
    memset(_sum, 0, sizeof _sum);
    DSPSplitComplex split = {_real, _imag};
    // the inverse of a true DFT comes out N times the signal, so 1/N with the window applied again.
    int fft = _format->fft;
    float scale = _level / (_format->scale * fft);
    for (int first = 0; first < _format->frames; first += kTogether) {
        int count = MIN(kTogether, _format->frames - first);
        const float *dc = _answer + at(_format, 0, channel, first), *nyquist = _answer + at(_format, _half, channel, first);
        for (int j = 0; j < count; j++) _reals[j][0] = dc[2 * j], _imags[j][0] = nyquist[2 * j];
        for (int k = 1; k < _half; k++) {
            const float *bin = _answer + at(_format, k, channel, first);
            for (int j = 0; j < count; j++) _reals[j][k] = bin[2 * j], _imags[j][k] = bin[2 * j + 1];
        }
        for (int j = 0; j < count; j++) {
            float *into = _sum + (first + j) * _format->hop;
            vDSP_DFT_Execute(_inverse, _reals[j], _imags[j], _real, _imag);
            vDSP_ztoc(&split, 1, (DSPComplex *)_frame, 2, _half);
            vDSP_vmul(_frame, 1, _window, 1, _frame, 1, fft);
            vDSP_vsma(_frame, 1, &scale, into, 1, into, 1, fft);
        }
    }
    vDSP_vmul(_sum + _half, 1, _envelope, 1, samples, 1, kKaraokeWindowFrames);
}

#pragma mark - the model

+ (BOOL)warmUp:(MLModel *)model error:(NSError **)error {
    const Format *format = formatOf(model);
    size_t floats = floatsOf(format);
    float *silence = calloc(floats, sizeof(float)), *out = malloc(floats * sizeof(float));
    BOOL ok = NO;
    NSError *failed = nil;   // held past the pool
    @autoreleasepool {
        MLMultiArray *input = silence && out ? inputOver(silence, format, &failed) : nil;
        MLDictionaryFeatureProvider *features = input ? [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{kInput: input} error:&failed] : nil;
        ok = features && predict(model, format, features, out, &failed);
    }
    // silence must come back as silence, not as the non-finite numbers a half-precision floor makes of it.
    for (size_t i = 0; ok && i < floats; i++) {
        if (isfinite(out[i])) continue;
        ok = NO;
        failed = errorOf(@"The model turned silence into numbers that are not finite");
    }
    if (!ok && error) *error = failed ?: errorOf(@"The model could not be warmed up");
    free(silence);
    free(out);
    return ok;
}

- (BOOL)separateLeft:(const float *)left right:(const float *)right vocalsLeft:(float *)vocalsLeft
         vocalsRight:(float *)vocalsRight error:(NSError **)error {
    [self analyzeLeft:left right:right];
    MLDictionaryFeatureProvider *features = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{kInput: _input} error:error];
    if (!features) return NO;
    os_unfair_lock_lock(&_lock);
    MLModel *fast = _fastFailed ? nil : _fast;
    os_unfair_lock_unlock(&_lock);
    BOOL done = fast && predict(fast, _format, features, _answer, nil);
    if (fast && !done) {
        os_unfair_lock_lock(&_lock);
        if (_fast == fast) _fastFailed = YES;
        os_unfair_lock_unlock(&_lock);
    }
    if (!done && !predict(_model, _format, features, _answer, error)) return NO;
    [self synthesizeChannel:0 into:vocalsLeft];
    [self synthesizeChannel:1 into:vocalsRight];
    return YES;
}

@end

// Hybrid Transformer Demucs (Meta, MIT) through Core ML: 7.8 seconds of a song in, its four parts out, of which the
// vocals of the last two seconds are used. the 5.8 seconds before them were heard already, so it needs no more read
// ahead than the other models. the network's core only, so the STFT around it is done here as the reference does it
// (HTDemucs._spec, _magnitude, _mask and _ispec).
//
// - n_fft 4096, hop 1024, a periodic Hann window, scaled by 1/64. the segment is padded by reflection so that frame f
//   covers the samples from f * 1024 - 1536 on, which makes 336 frames; the Nyquist bin is left out.
// - `mix` is [1, 2, 343980], and `mag` [1, 4, 2048, 336]: the left channel's real and imaginary parts, then the right's.
// - `wave` is [1, 4, 2, 343980] and `spec` [1, 4, 4, 2048, 336], the vocals last. a part is the sum of its wave and
//   the inverse STFT of its spec.
//
// on the processor only: in half precision the GPU's and the Neural Engine's answers are wrong.
//
// the Core ML version is t4t2k1m's, https://huggingface.co/t4t2k1m/metronitor-htdemucs-coreml.
#import <Accelerate/Accelerate.h>
#import <CoreML/CoreML.h>
#import "EeveeKaraoke.h"

enum {
    kSegment = kKaraokeMostContext + kKaraokeWindowFrames,
    kFFT = 4096,
    kBins = kFFT / 2,
    kHop = 1024,
    kFrames = 336,
    kLeft = 1536,                                   // the padding before the segment
    kPadded = (kFrames - 1) * kHop + kFFT,
    kParts = 4,                                     // of the song, the vocals last
    kFirst = (kKaraokeMostContext + kLeft - kFFT) / kHop + 1,   // the first frame that reaches into the window
    kUsed = kFrames - kFirst,
    kTogether = 8,                                  // frames whose bins are laid out in one pass
};
_Static_assert(kSegment == 343980, "the length the model takes");
_Static_assert(kPadded >= kLeft + kSegment, "the padding is not negative");

static NSError *errorOf(NSString *text) {
    return [NSError errorWithDomain:@"EeveeKaraoke" code:1 userInfo:@{NSLocalizedDescriptionKey: text}];
}

API_AVAILABLE(ios(16.0), macos(13.0))
static MLMultiArray *halfArray(NSArray<NSNumber *> *shape, NSError **error) {
    MLMultiArray *array = [[MLMultiArray alloc] initWithShape:shape dataType:MLMultiArrayDataTypeFloat16 error:error];
    [array getMutableBytesWithHandler:^(void *bytes, NSInteger size, NSArray<NSNumber *> *strides) { memset(bytes, 0, size); }];
    return array;
}

// whether `array` is `shape` in half precision with its last axis side by side.
API_AVAILABLE(ios(16.0), macos(13.0))
static BOOL reads(MLMultiArray *array, NSArray<NSNumber *> *shape) {
    return array.dataType == MLMultiArrayDataTypeFloat16 && [array.shape isEqualToArray:shape] && array.strides.lastObject.integerValue == 1;
}

static void widen(const _Float16 *from, float *to, size_t count) {
    vImage_Buffer half = {(void *)from, 1, count, count * sizeof(_Float16)}, full = {to, 1, count, count * sizeof(float)};
    vImageConvert_Planar16FtoPlanarF(&half, &full, kvImageNoFlags);
}

static void narrow(const float *from, _Float16 *to, size_t count) {
    vImage_Buffer full = {(void *)from, 1, count, count * sizeof(float)}, half = {to, 1, count, count * sizeof(_Float16)};
    vImageConvert_PlanarFtoPlanar16F(&full, &half, kvImageNoFlags);
}

@implementation EeveeKaraokeHTDemucs {
    MLModel *_model;
    MLMultiArray *_mix, *_mag;
    vDSP_DFT_Setup _forward, _inverse;
    float _window[kFFT], _frame[kFFT];
    float _real[kBins], _imag[kBins];
    float _reals[kTogether][kBins], _imags[kTogether][kBins];
    float *_padded, *_scaled;           // the segment padded; one channel of it, or of the answer
    float *_spec;                       // the vocals' frames that are used, a bin's side by side: 4 x kBins x kUsed
}

- (instancetype)initWithModel:(MLModel *)model {
    if (!(self = [super init])) return nil;
    NSDictionary *outputs = model.modelDescription.outputDescriptionsByName;
    if (!outputs[@"spec"] || !outputs[@"wave"]) return nil;
    _model = model;
    _forward = vDSP_DFT_zrop_CreateSetup(NULL, kFFT, vDSP_DFT_FORWARD);
    _inverse = vDSP_DFT_zrop_CreateSetup(_forward, kFFT, vDSP_DFT_INVERSE);
    _padded = calloc(kPadded, sizeof(float));
    _scaled = calloc(kSegment, sizeof(float));
    _spec = calloc((size_t)4 * kBins * kUsed, sizeof(float));
    _mix = halfArray(@[@1, @2, @(kSegment)], nil);
    _mag = halfArray(@[@1, @4, @(kBins), @(kFrames)], nil);
    if (!_forward || !_inverse || !_padded || !_scaled || !_spec || !_mix || !_mag) return nil;
    for (int n = 0; n < kFFT; n++) _window[n] = 0.5f * (1 - cosf(2 * (float)M_PI * n / kFFT));
    return self;
}

- (void)dealloc {
    if (_inverse) vDSP_DFT_DestroySetup(_inverse);
    if (_forward) vDSP_DFT_DestroySetup(_forward);
    free(_padded);
    free(_scaled);
    free(_spec);
}

- (int)contextFrames {
    return kKaraokeMostContext;
}

- (void)analyze:(const float *)samples channel:(int)channel scale:(float)scale {
    vDSP_vsmul(samples, 1, &scale, _scaled, 1, kSegment);
    [_mix getMutableBytesWithHandler:^(void *bytes, NSInteger size, NSArray<NSNumber *> *strides) {
        narrow(self->_scaled, (_Float16 *)bytes + channel * strides[1].integerValue, kSegment);
    }];
    // reflected at both ends, the edge sample itself not repeated.
    float *start = _padded + kLeft, *last = start + kSegment - 1;
    memcpy(start, _scaled, kSegment * sizeof(float));
    for (int i = 1; i <= kLeft; i++) start[-i] = start[i];
    for (int i = 1; i <= kPadded - kLeft - kSegment; i++) last[i] = last[-i];
    [_mag getMutableBytesWithHandler:^(void *bytes, NSInteger size, NSArray<NSNumber *> *strides) {
        NSInteger rows = strides[1].integerValue, row = strides[2].integerValue;
        _Float16 *real = (_Float16 *)bytes + 2 * channel * rows, *imag = real + rows;
        DSPSplitComplex split = {self->_real, self->_imag};
        // vDSP's real transform comes out twice the DFT.
        const float half = 0.5f / 64;
        for (int first = 0; first < kFrames; first += kTogether) {
            int count = MIN(kTogether, kFrames - first);
            for (int j = 0; j < count; j++) {
                vDSP_vmul(self->_padded + (first + j) * kHop, 1, self->_window, 1, self->_frame, 1, kFFT);
                vDSP_ctoz((const DSPComplex *)self->_frame, 2, &split, 1, kBins);
                vDSP_DFT_Execute(self->_forward, self->_real, self->_imag, self->_reals[j], self->_imags[j]);
                // the Nyquist bin's real part is where the DC bin's imaginary one would be.
                self->_imags[j][0] = 0;
            }
            for (int k = 0; k < kBins; k++) {
                for (int j = 0; j < count; j++) {
                    real[k * row + first + j] = (_Float16)(self->_reals[j][k] * half);
                    imag[k * row + first + j] = (_Float16)(self->_imags[j][k] * half);
                }
            }
        }
    }];
}

// the vocals of the window in `channel`, of what the model answered.
- (void)synthesize:(int)channel wave:(MLMultiArray *)wave scale:(float)scale into:(float *)vocals {
    enum { kBegins = kFirst * kHop - kLeft - kKaraokeMostContext };   // the first used frame's start, against the window's
    memset(_padded, 0, (kUsed * kHop + kFFT) * sizeof(float));
    const float *real = _spec + (size_t)2 * channel * kBins * kUsed, *imag = real + (size_t)kBins * kUsed;
    DSPSplitComplex split = {_real, _imag};
    // the inverse of a true DFT comes out N times the signal; the squared window's overlap-add at a quarter's hop is 1.5.
    const float back = 64.0f / kFFT / 1.5f;
    for (int first = 0; first < kUsed; first += kTogether) {
        int count = MIN(kTogether, kUsed - first);
        for (int k = 0; k < kBins; k++) {
            for (int j = 0; j < count; j++) {
                _reals[j][k] = real[(size_t)k * kUsed + first + j];
                _imags[j][k] = k ? imag[(size_t)k * kUsed + first + j] : 0;   // at 0, the Nyquist bin, which the model leaves out
            }
        }
        for (int j = 0; j < count; j++) {
            float *into = _padded + (first + j) * kHop;
            vDSP_DFT_Execute(_inverse, _reals[j], _imags[j], _real, _imag);
            vDSP_ztoc(&split, 1, (DSPComplex *)_frame, 2, kBins);
            vDSP_vmul(_frame, 1, _window, 1, _frame, 1, kFFT);
            vDSP_vsma(_frame, 1, &back, into, 1, into, 1, kFFT);
        }
    }
    [wave getBytesWithHandler:^(const void *bytes, NSInteger size) {
        widen((const _Float16 *)bytes + (kParts - 1) * wave.strides[1].integerValue + channel * wave.strides[2].integerValue + kKaraokeMostContext,
              self->_scaled, kKaraokeWindowFrames);
    }];
    vDSP_vadd(_scaled, 1, _padded - kBegins, 1, vocals, 1, kKaraokeWindowFrames);
    vDSP_vsmul(vocals, 1, &scale, vocals, 1, kKaraokeWindowFrames);
}

- (BOOL)separateLeft:(const float *)left right:(const float *)right vocalsLeft:(float *)vocalsLeft
         vocalsRight:(float *)vocalsRight error:(NSError **)error {
    left -= kKaraokeMostContext;
    right -= kKaraokeMostContext;
    // brought to a standard deviation of 1, as half precision has too little room for a quiet song. channels that cancel
    // out leave no middle to go by: a twentieth of the louder one's then.
    float half = 0.5f, mean, level, loud[2];
    vDSP_vasm(left, 1, right, 1, &half, _scaled, 1, kSegment);
    vDSP_normalize(_scaled, 1, NULL, 1, &mean, &level, kSegment);
    vDSP_rmsqv(left, 1, &loud[0], kSegment);
    vDSP_rmsqv(right, 1, &loud[1], kSegment);
    level = fmaxf(level, 0.05f * fmaxf(loud[0], loud[1])) + 1e-8f;
    [self analyze:left channel:0 scale:1 / level];
    [self analyze:right channel:1 scale:1 / level];

    NSError *failed = nil;
    MLDictionaryFeatureProvider *features = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{@"mix": _mix, @"mag": _mag} error:&failed];
    id<MLFeatureProvider> answer = features ? [_model predictionFromFeatures:features error:&failed] : nil;
    MLMultiArray *wave = [answer featureValueForName:@"wave"].multiArrayValue, *spec = [answer featureValueForName:@"spec"].multiArrayValue;
    if (!reads(wave, @[@1, @(kParts), @2, @(kSegment)]) || !reads(spec, @[@1, @(kParts), @4, @(kBins), @(kFrames)])) {
        if (error) *error = failed ?: errorOf(@"The model answered in a shape karaoke does not read");
        return NO;
    }
    [spec getBytesWithHandler:^(const void *bytes, NSInteger size) {
        NSInteger part = spec.strides[1].integerValue, plane = spec.strides[2].integerValue, row = spec.strides[3].integerValue;
        for (int p = 0; p < 4; p++) {
            for (int k = 0; k < kBins; k++) {
                widen((const _Float16 *)bytes + (kParts - 1) * part + p * plane + k * row + kFirst, self->_spec + ((size_t)p * kBins + k) * kUsed, kUsed);
            }
        }
    }];
    [self synthesize:0 wave:wave scale:level into:vocalsLeft];
    [self synthesize:1 wave:wave scale:level into:vocalsRight];
    // one number that is not finite would be heard, and so would everything the crossfade carries it into.
    float sums[2];
    vDSP_svesq(vocalsLeft, 1, &sums[0], kKaraokeWindowFrames);
    vDSP_svesq(vocalsRight, 1, &sums[1], kKaraokeWindowFrames);
    if (isfinite(sums[0] + sums[1])) return YES;
    if (error) *error = errorOf(@"The model answered with numbers that are not finite");
    return NO;
}

+ (BOOL)warmUp:(MLModel *)model error:(NSError **)error {
    NSError *failed = nil;   // held past the pool
    BOOL ok = NO;
    float *sound = calloc((size_t)kSegment + 2 * kKaraokeWindowFrames, sizeof(float));
    @autoreleasepool {
        EeveeKaraokeHTDemucs *separator = sound ? [[self alloc] initWithModel:model] : nil;
        float *out = sound + kSegment;
        ok = [separator separateLeft:sound + kKaraokeMostContext right:sound + kKaraokeMostContext vocalsLeft:out
                         vocalsRight:out + kKaraokeWindowFrames error:&failed];
    }
    free(sound);
    if (!ok && error) *error = failed ?: errorOf(@"The model could not be warmed up");
    return ok;
}

@end

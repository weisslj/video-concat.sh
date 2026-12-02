#!/usr/bin/env bash
#
# Concatenate (mobile) video files in different formats to a uniform 16/9 mp4 format
# that is small and simple enough to be played by TVs. Extra features:
# - normalize audio volume
# - short intro with filename between videos
# - rotation of videos (portrait vs landscape) is respected

set -e
set -o pipefail

if [ "$#" -lt 1 ]; then
    echo "Usage: OUTPUT=out.mp4 [BATCH_SIZE=10] [SKIPPED=skipped.txt] $0 in1.mp4 in2.mp4 ..."
    exit 1
fi

: "${OUTPUT:=out.mp4}"
: "${INTRO_DURATION:=2}" # seconds
: "${FFMPEG_VIDEO_OPTIONS:=-c:v libx264 -preset veryfast -profile:v baseline -crf 28}"  # >3x encode speed, about 1/3 output size
: "${FFMPEG_AUDIO_OPTIONS:=-ar 44100 -ac 2}"
: "${RESOLUTION:=1920x1080}"
: "${FRAMERATE:=30}"
: "${FONTSIZE:=100}"
: "${BATCH_SIZE:=10}"

if [[ ! "$BATCH_SIZE" =~ ^[1-9][0-9]*$ ]]; then
    echo "BATCH_SIZE must be a positive integer" >&2
    exit 1
fi

FRESOLUTION=${RESOLUTION/x/:}

skip_file() {
    local file=$1 reason=$2
    echo "Skipping $file: $reason" >&2
    if [[ -n "${SKIPPED:-}" ]]; then
        printf '%s\n' "$file" >> "$SKIPPED"
    fi
}

# Start each run with an empty list; do not create one unless requested.
if [[ -n "${SKIPPED:-}" ]]; then
    : > "$SKIPPED"
fi

# Keep large intermediate files on the same filesystem as the output,
# rather than filling the root filesystem when the inputs live on EBS.
output_dir=$(dirname -- "$OUTPUT")
partdir=$(mktemp -d "$output_dir/.video-concat.XXXXXXXX")
workdir=$(mktemp -d)
cleanup() {
    local status=$?
    rm -rf -- "$workdir"
    if (( status == 0 )); then
        rm -rf -- "$partdir"
    else
        echo "Intermediate batches retained in: $partdir" >&2
    fi
}
trap cleanup EXIT
intro="$workdir/intro.mp4"

if [[ -e "$OUTPUT" ]]; then
    echo "Output already exists: $OUTPUT" >&2
    exit 1
fi

inputs=()
filter=()
streams=()
i=0
attempt=0
batch=0
processed=0

encode_batch() {
    (( i > 0 )) || return 0

    local part filter_complex
    printf -v part '%s/part-%06d.mkv' "$partdir" "$batch"
    filter_complex="${filter[*]} ${streams[*]} concat=n=$((i*2)):v=1:a=1[v][a]"
    printf '%s\n' "$filter_complex" > "$workdir/filter.txt"

    echo "Encoding batch $((batch+1)) ($i clips, $processed already completed)"
    # FLAC avoids introducing independent AAC encoder delay at every batch
    # boundary. AAC is encoded just once after joining the batches.
    ffmpeg -filter_complex_threads 1 "${inputs[@]}" -filter_complex_script "$workdir/filter.txt" \
        -map '[v]' -map '[a]' $FFMPEG_VIDEO_OPTIONS -pix_fmt yuv420p \
        -c:a flac -ar 44100 -ac 2 "$part"

    # Entries are relative to the concat list, so spaces and quotes in the
    # output directory never need to be escaped in FFmpeg's file syntax.
    printf 'file part-%06d.mkv\n' "$batch" >> "$partdir/list.txt"
    processed=$((processed+i))
    batch=$((batch+1))
    inputs=()
    filter=()
    streams=()
    i=0
}

echo "step [1/3] create intro"
ffmpeg -f lavfi -i "color=black:s=$RESOLUTION:r=$FRAMERATE:d=$INTRO_DURATION" \
    -f lavfi -i "anullsrc=channel_layout=stereo:sample_rate=44100:d=$INTRO_DURATION" \
    -shortest -c:v libx264 -pix_fmt yuv420p -c:a aac -y "$intro"

echo "step [2/3] analyze and encode batches"
for file in "$@"; do
    attempt=$((attempt + 1))
    echo -ne "file $attempt / $#\r"

    if [[ ! -f "$file" || ! -r "$file" ]]; then
        skip_file "$file" "not a readable regular file"
        continue
    fi

    if ! video_streams=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_type -of csv=p=0 "$file"); then
        skip_file "$file" "cannot probe video stream"
        continue
    fi
    if [[ -z "$video_streams" ]]; then
        skip_file "$file" "no video stream"
        continue
    fi

    if ! audio_streams=$(ffprobe -v error -select_streams a -show_entries stream=codec_type -of csv=p=0 "$file"); then
        skip_file "$file" "cannot probe audio streams"
        continue
    fi
    if [[ -z "$audio_streams" ]]; then
        # If there is no audio, it is likely an incomplete short snippet.
        skip_file "$file" "no audio stream"
        continue
    fi

    # Use the video stream duration, not the container duration (which may
    # include longer audio). Fall back to container metadata if unavailable.
    video_duration=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of default=noprint_wrappers=1:nokey=1 "$file") || video_duration=
    if [[ ! "$video_duration" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        video_duration=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$file") || video_duration=
    fi
    if [[ ! "$video_duration" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        skip_file "$file" "cannot determine video duration"
        continue
    fi

    if ! loudnorm_json=$(ffmpeg -hide_banner -nostats -v info -i "$file" -filter:a loudnorm=I=-23:LRA=7:TP=-2:print_format=json -vn -sn -f null - 2>&1 | sed -n '/^{/,/^}/p'); then
        skip_file "$file" "audio analysis failed"
        continue
    fi
    if ! jq -e '[.input_i, .input_tp, .input_lra, .input_thresh, .target_offset] | all(.[]; type == "string")' <<< "$loudnorm_json" >/dev/null; then
        skip_file "$file" "missing or invalid loudnorm measurements"
        continue
    fi
    input_i=$(echo "$loudnorm_json" | jq -r .input_i)
    input_tp=$(echo "$loudnorm_json" | jq -r .input_tp)
    input_lra=$(echo "$loudnorm_json" | jq -r .input_lra)
    input_thresh=$(echo "$loudnorm_json" | jq -r .input_thresh)
    target_offset=$(echo "$loudnorm_json" | jq -r .target_offset)
    af=loudnorm=i=-23.0:lra=7.0:tp=-2.0:offset=$target_offset:measured_i=$input_i:measured_lra=$input_lra:measured_tp=$input_tp:measured_thresh=$input_thresh:linear=true
    # Skip normalization if partly invalid ("inf").
    if echo "$af" | grep -q inf ; then
        af=anull
    fi

    # Include relative directory names as separate lines in the intro.
    # Remove only the filename extension, not dots in parent directories.
    title=$file
    filename=${file##*/}
    if [[ "$filename" == *.* ]]; then
        title=${title%.*}
    fi
    title=${title#./}
    if ! title=$(printf '%s\n' "$title" | tr '/' '\n' | fold -s -w40); then
        skip_file "$file" "cannot format title"
        continue
    fi
    title_file="$workdir/title-$attempt.txt"
    if ! printf '%s\n' "$title" > "$title_file"; then
        skip_file "$file" "cannot write title file"
        continue
    fi

    # Only add inputs and filters after the file has passed all checks.
    # Concat uses the longest stream in each segment. Trim AAC padding from
    # the intro to avoid adding a small audio delay at every boundary.
    inputs+=(-threads 1 -i "$intro" -threads 1 -i "$file")
    filter+=("[$((i*2)):a]atrim=duration=$INTRO_DURATION,asetpts=PTS-STARTPTS[aintro$i];")
    filter+=("[$((i*2)):v]drawtext=textfile=$title_file:expansion=none:fontcolor=white:fontsize=$FONTSIZE:x=(w-text_w)/2:y=(h-text_h)/2[vtitle$i];")
    filter+=("[$((i*2+1)):v]setpts=PTS-STARTPTS,fps=$FRAMERATE,scale=$FRESOLUTION:force_original_aspect_ratio=decrease,pad=$FRESOLUTION:(ow-iw)/2:(oh-ih)/2,setsar=1[v$i];")
    # Pad short soundtracks with silence and trim longer soundtracks to
    # the video duration. Reset timestamps for each concat segment.
    filter+=("[$((i*2+1)):a]$af,apad,atrim=duration=$video_duration,asetpts=PTS-STARTPTS[a$i];")
    streams+=("[vtitle$i][aintro$i] [v$i][a$i]")
    i=$((i+1))
    if (( i == BATCH_SIZE )); then
        encode_batch
    fi
done
echo

encode_batch

if (( processed == 0 )); then
    echo "No videos with audio to concatenate" >&2
    exit 1
fi

echo "step [3/3] join $batch batches"
# The H.264 bitstream is copied; only the concatenated FLAC audio is
# encoded to AAC, with a single encoder delay for the entire output.
ffmpeg -f concat -safe 0 -i "$partdir/list.txt" -map 0:v:0 -map 0:a:0 \
    -c:v copy -c:a aac -b:a 128k $FFMPEG_AUDIO_OPTIONS \
    -af 'aresample=async=1000:first_pts=0' -movflags +faststart "$partdir/final.mp4"

# Publish only a completely written output; both paths are on the same volume.
mv -- "$partdir/final.mp4" "$OUTPUT"

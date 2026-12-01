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
    echo "Usage: OUTPUT=out.mp4 $0 in1.mp4 in2.mp4 ..."
    exit 1
fi

: "${OUTPUT:=out.mp4}"
: "${INTRO_DURATION:=2}" # seconds
: "${FFMPEG_VIDEO_OPTIONS:=-c:v libx264 -preset veryfast -profile:v baseline -crf 28}"  # >3x encode speed, about 1/3 output size
: "${FFMPEG_AUDIO_OPTIONS:=-ar 44100 -ac 2}"
: "${RESOLUTION:=1920x1080}"
: "${FRAMERATE:=30}"
: "${FONTSIZE:=100}"

FRESOLUTION=${RESOLUTION/x/:}

intro=$(mktemp --suffix=.mp4)
inputs=()
filter=()
streams=()
title_files=()
i=0
echo "step [1/3] analyze audio"
for file in "$@"; do
    echo -ne "file $((i+1)) / $#\r"
    title=$(basename -- "$file")
    title=${title%.*}
    title=$(printf '%s\n' "$title" | fold -s -w40)

    has_audio=$(ffprobe -v error -select_streams a -show_entries stream=codec_type -of csv=p=0 "$file" | grep -q audio && echo yes || echo no)
    if [ "$has_audio" != yes ] ; then
        # if no audio, then likely some broken short snippet, so skip
        echo "Skipping video without audio: $file" >&2
        continue
    fi

    # Concat uses the longest stream in each segment. Trim AAC padding from
    # the intro to avoid adding a small audio delay at every boundary.
    inputs+=(-i "$intro")
    filter+=("[$((i*2)):a]atrim=duration=$INTRO_DURATION,asetpts=PTS-STARTPTS[aintro$i];")
    # Use a text file so punctuation and percent signs in filenames cannot
    # be interpreted as drawtext options or expansion sequences.
    title_file=$(mktemp)
    title_files+=("$title_file")
    printf '%s\n' "$title" > "$title_file"
    filter+=("[$((i*2)):v]drawtext=textfile=$title_file:expansion=none:fontcolor=white:fontsize=$FONTSIZE:x=(w-text_w)/2:y=(h-text_h)/2[vtitle$i];")

    inputs+=(-i "$file")

    # Use the video stream duration, not the container duration (which may
    # include longer audio). Fall back to container metadata if unavailable.
    video_duration=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of default=noprint_wrappers=1:nokey=1 "$file")
    if [[ ! "$video_duration" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        video_duration=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$file")
    fi
    if [[ ! "$video_duration" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        echo "Cannot determine video duration: $file" >&2
        exit 1
    fi
    filter+=("[$((i*2+1)):v]setpts=PTS-STARTPTS,fps=$FRAMERATE,scale=$FRESOLUTION:force_original_aspect_ratio=decrease,pad=$FRESOLUTION:(ow-iw)/2:(oh-ih)/2,setsar=1[v$i];")

    if ! loudnorm_json=$(ffmpeg -hide_banner -nostats -v info -i "$file" -filter:a loudnorm=print_format=json -vn -sn -f null - 2>&1 | sed -n '/^{/,/^}/p'); then
        echo "Audio analysis failed: $file" >&2
        exit 1
    fi
    if ! jq -e '[.input_i, .input_tp, .input_lra, .input_thresh, .target_offset] | all(.[]; type == "string")' <<< "$loudnorm_json" >/dev/null; then
        echo "Missing or invalid loudnorm measurements: $file" >&2
        exit 1
    fi
    input_i=$(echo "$loudnorm_json" | jq -r .input_i)
    input_tp=$(echo "$loudnorm_json" | jq -r .input_tp)
    input_lra=$(echo "$loudnorm_json" | jq -r .input_lra)
    input_thresh=$(echo "$loudnorm_json" | jq -r .input_thresh)
    target_offset=$(echo "$loudnorm_json" | jq -r .target_offset)
    af=loudnorm=i=-23.0:lra=7.0:tp=-2.0:offset=$target_offset:measured_i=$input_i:measured_lra=$input_lra:measured_tp=$input_tp:measured_thresh=$input_thresh:linear=true
    # skip normalization if partly invalid ("inf")
    if echo "$af" | grep -q inf ; then
        af=anull
    fi

    # Pad short soundtracks with silence and trim longer soundtracks to
    # the video duration. Reset timestamps for each concat segment.
    filter+=("[$((i*2+1)):a]$af,apad,atrim=duration=$video_duration,asetpts=PTS-STARTPTS[a$i];")
    streams+=("[vtitle$i][aintro$i] [v$i][a$i]")
    i=$((i+1))
done
echo

if (( i == 0 )); then
    echo "No videos with audio to concatenate" >&2
    exit 1
fi

echo "step [2/3] create intro"
ffmpeg -f lavfi -i "color=black:s=$RESOLUTION:r=$FRAMERATE:d=$INTRO_DURATION" -f lavfi -i "anullsrc=channel_layout=stereo:sample_rate=44100:d=$INTRO_DURATION" -shortest -c:v libx264 -c:a aac -y "$intro"

echo "step [3/3] encode video"
filter_complex="${filter[*]} ${streams[*]} concat=n=$((i*2)):v=1:a=1[v][a]"
filter_complex_script=$(mktemp)
echo "$filter_complex" > "$filter_complex_script"
cmd=(ffmpeg "${inputs[@]}" -filter_complex_script "$filter_complex_script" -map "[v]" -map "[a]" $FFMPEG_VIDEO_OPTIONS $FFMPEG_AUDIO_OPTIONS "$OUTPUT")
"${cmd[@]}"
rm -f "$intro"
rm -f "$filter_complex_script"
rm -f "${title_files[@]}"

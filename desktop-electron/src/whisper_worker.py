"""Decode local audio and transcribe it with the bundled model."""
from pathlib import Path
import subprocess
import sys

from audio_pipeline import AudioDecodeError, decode_audio_chunks, pcm_wave_file


def transcribe(binary, model, audio, language, workspace):
    with decode_audio_chunks(audio) as chunks:
        # The shared decoder enforces the 10-minute limit before inference.
        pcm = b"".join(chunks)

    result = workspace / "transcript"
    with pcm_wave_file(pcm, directory=workspace) as wav:
        subprocess.run([
            binary, "--model", model, "--language", language, "--file", str(wav),
            "--no-prints", "--no-timestamps", "--output-txt", "--output-file", str(result),
        ], check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    with result.with_suffix(".txt").open(encoding="utf-8") as source:
        text = source.read(200001).strip()
    if len(text) > 200000:
        raise AudioDecodeError("The model output exceeded the transcript size limit")
    return text


if __name__ == "__main__":
    binary, model, audio, language, workspace = sys.argv[1:]
    try:
        sys.stdout.write(transcribe(binary, model, audio, language, Path(workspace)))
    except subprocess.CalledProcessError:
        sys.exit("The bundled Whisper model could not transcribe this file.")
    except (AudioDecodeError, OSError) as error:
        sys.exit(str(error))

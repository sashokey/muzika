import sys
import wave


def write_stereo(path: str) -> None:
    with wave.open(path, "wb") as file:
        file.setnchannels(2)
        file.setsampwidth(2)
        file.setframerate(48_000)
        file.writeframes(bytes(48_000 * 2 * 4))


if __name__ == "__main__":
    write_stereo(sys.argv[1])

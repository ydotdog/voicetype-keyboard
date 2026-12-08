"""Build the existing company site's VoiceType product, support, and privacy pages."""
from pathlib import Path
import html
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SITE = ROOT / "website" / "voicetype"


def render_markdown(path: Path) -> str:
    source = path.read_text()
    source = re.sub(r"^Public URL:.*\n", "", source, flags=re.MULTILINE)
    result = subprocess.run(["pandoc", "--from=gfm", "--to=html5"], input=source,
                            text=True, check=True, capture_output=True).stdout
    return result.replace("<table>", '<div class="table-scroll" tabindex="0" role="region" aria-label="Data collection details"><table>').replace("</table>", "</table></div>")


def page(title: str, description: str, body: str, section: str = "") -> str:
    links = [("", "VoiceType"), ("support/", "Support"), ("privacy/", "Privacy")]
    nav = "".join(f'<a href="/voicetype/{path}"' + (' aria-current="page"' if section == path else '') + f'>{name}</a>' for path, name in links)
    return f'''<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>{html.escape(title)} · Apeonwheels</title><meta name="description" content="{html.escape(description, quote=True)}">
<link rel="canonical" href="https://apeonwheels.com/voicetype/{section}"><link rel="stylesheet" href="/voicetype/site.css">
</head><body><a class="skip" href="#main">Skip to content</a>
<header><div class="wrap top"><a class="brand" href="/">Apeonwheels</a><nav aria-label="VoiceType navigation">{nav}</nav></div></header>
<main id="main" class="wrap">{body}</main>
<footer><div class="wrap">© 2026 Apeonwheels Inc. · <a href="mailto:kyleqi@apeonwheels.com">kyleqi@apeonwheels.com</a></div></footer></body></html>
'''


product = '''<h1>VoiceType</h1>
<p class="lede">Say it. It's typed. A voice dictation keyboard for iPhone and iPad.</p>
<p>Switch to the VoiceType keyboard in any app, tap the microphone, and speak. Your words appear in the text field where you started, without leaving the app.</p>
<div class="grid"><section class="card"><h2>Dictate where you type</h2><p>Tap to start and tap to finish, or hold to talk and let go. The text is inserted into the field you started in. If you move to another field during the clip, the text is saved in History instead.</p></section>
<section class="card"><h2>Your words and languages</h2><p>Choose up to three languages and save names or phrases in a personal vocabulary so they are spelled the way you write them.</p></section>
<section class="card"><h2>Nothing gets lost</h2><p>Copy earlier transcripts from History. If a clip cannot be transcribed, the recording stays on your device so you can retry.</p></section>
<section class="card"><h2>Pay as you go</h2><p>Buy credit through the App Store and spend it as you dictate. No subscription, no automatic top-up, and credit does not expire.</p></section></div>
<h2>How it works</h2><ol><li>Open VoiceType, sign in with Apple, and allow the microphone.</li><li>Turn on the VoiceType keyboard and Allow Full Access in iOS Settings.</li><li>In any app, hold the globe key, choose VoiceType, and speak.</li></ol>
<p>Dictation needs an internet connection and credit. Third-party keyboards are unavailable in password fields and in some apps.</p>
<section class="notice"><h2 style="margin-top:0">Your speech and your privacy</h2><p>The microphone is on only while you dictate. VoiceType sends each clip, your language choices, and vocabulary hints to our server and to OpenAI to be transcribed. We do not keep your audio. What you type on the VoiceType keyboard is never stored or sent. We do not sell your data, track you across apps, or include advertising SDKs.</p><p>Read the <a href="/voicetype/privacy/">Privacy Policy</a> for details on data, AI providers, and account deletion.</p></section>
<h2>Need a hand?</h2><p>See the <a href="/voicetype/support/">setup guide and support</a>, or email <a href="mailto:kyleqi@apeonwheels.com">kyleqi@apeonwheels.com</a>.</p>
<section class="lang-note" lang="zh-Hans"><h2>开口说，文字就到</h2><p>VoiceType 是 iPhone 和 iPad 上的语音输入键盘。在任意 App 切换到 VoiceType 键盘，点一下麦克风开始说话，文字会输入到开始录音时所在的输入框，不需要离开正在使用的 App。你可以选择语言、保存常用的人名和词汇，并在历史记录中复制转写或重试失败的录音。</p><p>只有在录音时麦克风才会打开。语音转写需要网络和余额，音频由 VoiceType 服务器转交 OpenAI 处理，我们不保存音频。通过 App Store 购买点数包，没有订阅，不会自动续费。查看<a href="/voicetype/support/#简体中文帮助">中文帮助</a>。</p></section>'''

SITE.mkdir(parents=True, exist_ok=True)
(SITE / "index.html").write_text(page("VoiceType", "VoiceType, a speech-to-text keyboard for iPhone and iPad by Apeonwheels Inc.", product))
for section, name, source in [("privacy", "Privacy Policy", "PRIVACY_POLICY.md"), ("support", "Support", "SUPPORT.md")]:
    folder = SITE / section
    folder.mkdir(exist_ok=True)
    (folder / "index.html").write_text(page(f"VoiceType {name}", f"{name} for VoiceType by Apeonwheels Inc.", render_markdown(ROOT / "docs" / source), section + "/"))
print("Built VoiceType product, privacy, and support pages.")

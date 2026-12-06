# VoiceType company pages

- https://apeonwheels.com/voicetype/ (product), `/privacy/`, `/support/`.
- Privacy and support are built from `docs/PRIVACY_POLICY.md` and
  `docs/SUPPORT.md`; the product page template is in `build_company_pages.py`.
  Rebuild all three with `python3 website/build_company_pages.py` (needs Pandoc).
- `python3 website/deploy_company_pages.py` publishes them. It replaces only the
  `voicetype/` folder of the company site, keeps the previous copy, and puts it
  back if the new pages or any other page of the site fail to load. Publishing
  is the owner's call.
- `voicetype.y.dog/privacy`, `/privacy-policy`, `/support` and `/help` must keep
  redirecting to these pages: app builds already on people's phones link there.

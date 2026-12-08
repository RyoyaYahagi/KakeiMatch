import { expect, it } from 'vitest';
import { removeFeedbackSecrets, sanitizeFeedbackDiagnostics, sanitizeFeedbackMessage } from './feedback-sanitizer';
it('removes quoted credential values containing spaces before encrypted persistence', () => {
  const message = '報告 {"password": "secret phrase with spaces", "Cookie": "session=private cookie", "Authorization": "Basic private header"}';
  const clean = removeFeedbackSecrets(message);
  for (const secret of ['secret phrase', 'private cookie', 'private header']) expect(clean).not.toContain(secret);
  expect(clean).toContain('報告');
});
it('removes fullwidth secrets via NFKC normalization before encrypted persistence', () => {
  const message = [
    '報告 ｐａｓｓｗｏｒｄ：ｓｅｃｒｅｔ１２３',
    'ａｐｉ＿ｋｅｙ＝ｔｏｐｓｅｃｒｅｔｋｅｙ',
    'Ａｕｔｈｏｒｉｚａｔｉｏｎ：　Ｂｅａｒｅｒ　ａｂｃ．ｄｅｆ．ｇｈｉ',
    'Ｇｏｏｇｌｅ　ＡＩｚａ１２３４５６７８９０１２３４５６７８９０１２３４５６７８９０',
    'ＯｐｅｎＡＩ　ｓｋ－ｐｒｏｊ－１２３４５６７８９０１２３４５６７８９０１２３４５６７８９０',
    '連絡先 test@example.com',
  ].join('\n');
  const clean = removeFeedbackSecrets(message);

  for (const leaked of [
    'secret123',
    'ｓｅｃｒｅｔ１２３',
    'topsecretkey',
    'ｔｏｐｓｅｃｒｅｔｋｅｙ',
    'abc.def.ghi',
    'ａｂｃ．ｄｅｆ．ｇｈｉ',
    'AIza',
    'ＡＩｚａ',
    'sk-proj-',
    'ｓｋ－ｐｒｏｊ－',
  ]) {
    expect(clean).not.toContain(leaked);
  }
  expect(clean).toContain('[秘密情報を削除]');
  expect(clean).toContain('報告');
  expect(clean).toContain('test@example.com');
});
it('drops unknown diagnostic keys instead of persisting free-form data', () => {
  expect(sanitizeFeedbackDiagnostics({ version: 1, currentScreen: 'records', network: 'online', events: [], merchant: 'private merchant' })).toBeNull();
});
it('redacts fullwidth phone numbers, prolonged-mark phone numbers, fullwidth emails, and 7-digit postal codes', () => {
  const message = [
    '連絡先は ０９０－１２３４－５６７８ です。',
    '長音符入り 090ー1234ー5678 と ０３ー１２３４ー５６７８。',
    'メールは user＠example.com と ｔｅｓｔ＠ｅｘａｍｐｌｅ．ｊｐ です。',
    '郵便番号は 123-4567、〒987-6543、１００－０００１、150ー0001 です。',
  ].join('\n');
  const clean = sanitizeFeedbackMessage(message);

  for (const leaked of [
    '090',
    '０９０',
    '1234',
    '１２３４',
    '5678',
    '５６７８',
    'user',
    'test',
    'example.com',
    'example.jp',
    '123-4567',
    '987-6543',
    '100-0001',
    '１００',
    '150ー0001',
  ]) {
    expect(clean).not.toContain(leaked);
  }
  expect(clean).toContain('[電話番号]');
  expect(clean).toContain('[メールアドレス]');
  expect(clean).toContain('[郵便番号]');
  expect(clean).toContain('連絡先は');
});

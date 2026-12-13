import { test, expect } from '@playwright/test';

test('opening a new note cannot pull focus back from the text field on the next frame', async ({ page }) => {
  await page.goto('/?demo=1&fixture=empty');
  const create = page.getByRole('main').getByRole('button', { name: 'New note', exact: true });
  await expect(create).toBeVisible();
  // Move focus as soon as the editor mounts, before the next animation frame.
  await create.evaluate(button => new Promise<void>(resolve => {
    const observer = new MutationObserver(() => {
      const body = document.querySelector<HTMLTextAreaElement>('main textarea');
      if (!body) return;
      observer.disconnect();
      body.focus();
      requestAnimationFrame(() => resolve());
    });
    observer.observe(document.querySelector('main')!, { childList: true, subtree: true });
    (button as HTMLButtonElement).click();
  }));
  const body = page.getByRole('textbox', { name: 'Note text', exact: true });
  await expect(body).toBeFocused();
  await page.keyboard.insertText('First line\nВторая строка');
  await expect(body).toHaveValue('First line\nВторая строка');
  const title = page.getByRole('textbox', { name: 'Note title', exact: true });
  await expect(title).toHaveValue('');
  await page.getByRole('button', { name: 'New note', exact: true }).first().click();
  await page.getByRole('button', { name: 'Discard changes', exact: true }).click();
  await expect(title).toBeFocused();
  await expect(body).toHaveValue('');
});

test('empty library creates a folder and a real editable note, navigation protects drafts', async ({ page }) => {
  await page.goto('/?demo=1&fixture=empty');
  await expect(page.getByText('Demo library', { exact: true })).toBeVisible();
  await page.getByRole('button', { name: 'New folder', exact: true }).first().click();
  await page.getByLabel('Folder name', { exact: true }).fill('Research');
  await page.getByRole('button', { name: 'Create', exact: true }).click();
  await expect(page.getByLabel('Active folder')).toHaveValue(/.+/);
  await page.getByRole('main').getByRole('button', { name: 'New note', exact: true }).click();
  await page.getByRole('textbox', { name: 'Note title', exact: true }).fill('Idea for the pilot');
  await page.getByRole('textbox', { name: 'Note text', exact: true }).fill('Keep the original English text.\nНе переводить мои заметки.');
  await page.getByRole('button', { name: 'Meetings', exact: true }).click();
  await expect(page.getByRole('dialog', { name: 'Save changes to this note?' })).toBeVisible();
  await page.getByRole('button', { name: 'Keep editing', exact: true }).click();
  await expect(page.getByRole('textbox', { name: 'Note text', exact: true })).toHaveValue(/Не переводить/);
  await page.getByRole('button', { name: 'Save', exact: true }).click();
  await expect(page.getByText('Saved', { exact: true })).toBeVisible();
  await page.getByRole('button', { name: 'Meetings', exact: true }).click();
  await page.getByRole('button', { name: 'Notes', exact: true }).click();
  await page.getByRole('button', { name: /Idea for the pilot/ }).click();
  await expect(page.getByRole('textbox', { name: 'Note text', exact: true })).toHaveValue('Keep the original English text.\nНе переводить мои заметки.');
});

test('folder collapse preserves visible scope, stale meeting results cannot replace a newer selection', async ({ page }) => {
  await page.goto('/?demo=1');
  await page.getByRole('button', { name: 'Синк с командой', exact: false }).click();
  await page.getByRole('button', { name: 'Английский · первый урок', exact: false }).click();
  await expect(page.getByRole('main').getByRole('heading', { name: 'Английский · первый урок' })).toBeVisible();
  await page.waitForTimeout(350);
  await expect(page.getByRole('main').getByRole('heading', { name: 'Английский · первый урок' })).toBeVisible();
  await page.getByRole('tab', { name: 'Transcript', exact: true }).click();
  await expect(page.getByText('Could you tell me about the project you are working on?', { exact: true })).toBeVisible();
  await page.getByRole('navigation', { name: 'Folders', exact: true }).getByRole('button', { name: 'Английский', exact: true }).click();
  await page.getByRole('button', { name: 'Folders', exact: true }).click();
  await expect(page.getByRole('navigation', { name: 'Folders', exact: true })).not.toBeVisible();
  await expect(page.getByLabel('Active folder')).toHaveValue('english');
  await expect(page.locator('.scope-name')).toBeVisible();
  await expect(page.getByRole('button', { name: 'Calendar', exact: true })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Record', exact: true })).toHaveCount(0);
});

test('language and theme change only interface, keyboard search opens library results', async ({ page }) => {
  await page.goto('/?demo=1');
  await page.getByRole('button', { name: 'Settings', exact: true }).first().click();
  await page.getByLabel('Interface language', { exact: true }).selectOption('ru');
  await expect(page.getByRole('dialog', { name: 'Настройки', exact: true })).toBeVisible();
  await page.getByLabel('Оформление', { exact: true }).selectOption('dark');
  await page.getByRole('button', { name: 'Готово', exact: true }).click();
  await expect(page.getByRole('button', { name: 'Синк с командой', exact: false })).toBeVisible();
  await expect(page.locator('html')).toHaveAttribute('lang', 'ru');
  await expect(page.locator('html')).toHaveAttribute('data-appearance', 'dark');
  await page.keyboard.press(process.platform === 'darwin' ? 'Meta+k' : 'Control+k');
  await expect(page.getByRole('searchbox', { name: 'Поиск по библиотеке', exact: true })).toBeFocused();
  await page.getByRole('searchbox', { name: 'Поиск по библиотеке', exact: true }).fill('онбординга');
  await expect(page.getByRole('button', { name: /План пилота/ })).toBeVisible();
  await page.getByRole('button', { name: /План пилота/ }).click();
  await expect(page.getByRole('textbox', { name: 'Текст заметки', exact: true })).toHaveValue(/Подготовить сценарий онбординга/);
  await page.reload();
  await expect(page.getByRole('button', { name: 'Настройки', exact: true }).first()).toBeVisible();
});

test('browser without an explicit preview cannot show fake personal data', async ({ page }) => {
  await page.goto('/');
  await expect(page.getByRole('heading', { name: 'Open the desktop application to use your library.' })).toBeVisible();
  await expect(page.getByText('Demo library', { exact: true })).toHaveCount(0);
  await expect(page.getByRole('alert')).toHaveCount(0);
  await expect(page.getByRole('button', { name: /Синк с командой/ })).toHaveCount(0);
});


test('folder rename refreshes attached note revisions, and folder drafts prevent unloading', async ({ page }) => {
  await page.goto('/?demo=1');
  await page.getByRole('button', { name: 'Notes', exact: true }).click();
  await page.getByRole('button', { name: /План пилота/ }).click();
  await page.getByRole('button', { name: 'Rename folder: Работа', exact: true }).click();
  await page.getByLabel('Folder name', { exact: true }).fill('Рабочие встречи');
  const prevented = await page.evaluate(() => {
    const event = new Event('beforeunload', { cancelable: true });
    window.dispatchEvent(event);
    return event.defaultPrevented;
  });
  expect(prevented).toBe(true);
  await page.getByRole('button', { name: 'Rename', exact: true }).click();
  await expect(page.getByRole('dialog')).toHaveCount(0);
  await page.getByRole('textbox', { name: 'Note text', exact: true }).fill('Changed after folder rename');
  await page.getByRole('button', { name: 'Save', exact: true }).click();
  await expect(page.getByText('Saved', { exact: true })).toBeVisible();
  await expect(page.getByRole('alert')).toHaveCount(0);
});


test('global search shortcut stays inside a modal and language changes preserve focus', async ({ page }) => {
  await page.goto('/?demo=1');
  await page.getByRole('button', { name: 'Settings', exact: true }).first().click();
  const picker = page.getByLabel('Interface language', { exact: true });
  await picker.focus();
  await page.keyboard.press(process.platform === 'darwin' ? 'Meta+k' : 'Control+k');
  await expect(picker).toBeFocused();
  await expect(page.getByRole('searchbox')).toHaveCount(0);
  await picker.selectOption('ru');
  await expect(page.getByLabel('Язык интерфейса', { exact: true })).toBeFocused();
  await page.keyboard.press('Escape');
  await expect(page.getByRole('dialog')).toHaveCount(0);
  await page.getByRole('button', { name: 'Новая папка', exact: true }).first().click();
  const name = page.getByLabel('Название папки', { exact: true });
  await name.fill('Draft folder');
  await page.keyboard.press(process.platform === 'darwin' ? 'Meta+k' : 'Control+k');
  await expect(name).toBeFocused();
  await expect(name).toHaveValue('Draft folder');
  await expect(page.getByRole('searchbox')).toHaveCount(0);
});


test('Windows shortcuts ignore alternate modifiers and Ctrl-S saves the first note', async ({ page }) => {
  await page.addInitScript(() => Object.defineProperty(navigator, 'platform', { value: 'Win32', configurable: true }));
  await page.goto('/?demo=1&fixture=empty');
  await page.getByRole('main').getByRole('button', { name: 'New note', exact: true }).click();
  await page.getByRole('textbox', { name: 'Note title', exact: true }).fill('Windows draft');
  const text = page.getByRole('textbox', { name: 'Note text', exact: true });
  await text.fill('Сохранить исходный текст.');
  await text.focus();
  await page.keyboard.press('Control+Alt+k');
  await expect(page.getByRole('searchbox')).toHaveCount(0);
  await expect(text).toBeFocused();
  await page.keyboard.press('Control+Shift+k');
  await expect(page.getByRole('searchbox')).toHaveCount(0);
  await expect(text).toBeFocused();
  await text.dispatchEvent('keydown', { key: 'ы', code: 'KeyS', ctrlKey: true });
  await expect(page.getByText('Saved', { exact: true })).toBeVisible();
  await text.fill('Сохранить через Ctrl+S.');
  await page.keyboard.press('Control+s');
  await expect(page.getByText('Saved', { exact: true })).toBeVisible();
  await text.dispatchEvent('keydown', { key: 'л', code: 'KeyK', ctrlKey: true });
  const search = page.getByRole('searchbox', { name: 'Search library', exact: true });
  await expect(search).toBeFocused();
  await search.fill('Windows draft');
  await expect(page.getByRole('button', { name: /Windows draft/ })).toBeVisible();
  await expect(page.getByRole('textbox', { name: 'Note text', exact: true })).toHaveValue('Сохранить через Ctrl+S.');
});


test('a failed native library load stays distinct from an empty library and can recover', async ({ page }) => {
  await page.addInitScript(() => {
    let readable = false;
    Object.defineProperty(window, '__AFTER_TEST_LIBRARY_READY__', {value: () => { readable = true; }, configurable: true});
    const bridge = {invoke: async (command: string) => {
      if (command !== 'get_workspace') throw {code:'ENGINE_FAILURE',message:'Synthetic unsupported operation'};
      if (!readable) throw {code:'ENGINE_FAILURE',message:'Synthetic startup failure'};
      return {folders:[],meetings:[],notes:[],capabilities:{library:true,recording:false,calendar:false,assistant:false,cards:false,tasks:false}};
    }};
    Object.defineProperty(window, '__TAURI_INTERNALS__', {value:bridge,configurable:true});
  });
  await page.goto('/');
  await expect(page.getByRole('heading', {name:'Could not open the library.',exact:true})).toBeVisible();
  await expect(page.getByRole('heading', {name:'No meetings here yet',exact:true})).toHaveCount(0);
  await expect(page.getByRole('main').getByRole('button', {name:'New note',exact:true})).toHaveCount(0);
  await page.evaluate(() => (window as unknown as {__AFTER_TEST_LIBRARY_READY__: () => void}).__AFTER_TEST_LIBRARY_READY__());
  await page.getByRole('main').getByRole('button', {name:'Try again',exact:true}).click();
  await expect(page.getByRole('main').getByRole('heading', {name:'No meetings here yet',exact:true})).toBeVisible();
  await expect(page.getByRole('main').getByRole('button', {name:'New note',exact:true})).toBeVisible();
  await expect(page.getByRole('heading', {name:'Could not open the library.',exact:true})).toHaveCount(0);
});

test('import protects an active operation and opens the resulting meeting in all folders', async ({ page }) => {
  await page.goto('/?demo=1&fixture=empty&import=slow');
  await page.getByRole('button', { name: 'New folder', exact: true }).first().click();
  await page.getByLabel('Folder name', { exact: true }).fill('Selected folder');
  await page.getByRole('button', { name: 'Create', exact: true }).click();
  await expect(page.getByLabel('Active folder')).toHaveValue(/.+/);
  await page.getByRole('button', { name: 'Import recording', exact: true }).click();
  await expect(page.getByRole('dialog', { name: 'Choose or import a recording…' })).toBeVisible();
  expect(await page.evaluate(() => {
    const event = new Event('beforeunload', { cancelable: true });
    window.dispatchEvent(event);
    return event.defaultPrevented;
  })).toBe(true);
  await expect(page.getByRole('main').getByRole('heading', { name: 'Imported fixture' })).toBeVisible();
  await expect(page.getByLabel('Active folder')).toHaveValue('');
  await expect(page.getByRole('dialog')).toHaveCount(0);
});

test('cancelled import leaves the library unchanged and failed import reports recovery', async ({ page }) => {
  await page.goto('/?demo=1&fixture=empty');
  await page.getByRole('button', { name: 'Import recording', exact: true }).click();
  await expect(page.getByRole('dialog')).toHaveCount(0);
  await expect(page.getByRole('button', { name: /Imported fixture/ })).toHaveCount(0);
  await page.goto('/?demo=1&fixture=empty&import=fail');
  await page.getByRole('button', { name: 'Import recording', exact: true }).click();
  await expect(page.getByRole('alert')).toContainText('The original was not changed');
  await expect(page.getByRole('dialog')).toHaveCount(0);
});

test('recording stays visible after interface reload and stops without discarding the library', async ({ page }) => {
  await page.goto('/?demo=1&fixture=empty&recording=1');
  await page.getByRole('button', { name: 'Record meeting', exact: true }).click();
  await page.getByLabel('Meeting title').fill('Windows meeting');
  await page.getByRole('button', { name: 'Start recording', exact: true }).click();
  await expect(page.getByRole('button', { name: /Stop and save/ })).toBeVisible();
  expect(await page.evaluate(() => { const e = new Event('beforeunload', { cancelable: true }); window.dispatchEvent(e); return e.defaultPrevented; })).toBe(true);
  await page.reload();
  await expect(page.getByRole('button', { name: /Stop and save/ })).toBeVisible();
  await page.getByRole('button', { name: /Stop and save/ }).click();
  await expect(page.getByText('Recording saved.', { exact: true })).toBeVisible();
  await expect(page.getByRole('button', { name: /Windows meeting/ })).toBeVisible();
});


test('an in-flight import can be cancelled without creating a meeting', async ({ page }) => {
  await page.goto('/?demo=1&fixture=empty&import=slow');
  await page.getByRole('button', { name: 'Import recording', exact: true }).click();
  const dialog = page.getByRole('dialog', { name: 'Choose or import a recording…' });
  await expect(dialog.getByRole('progressbar')).toBeVisible();
  await dialog.getByRole('button', { name: 'Cancel', exact: true }).click();
  await expect(dialog).not.toBeVisible();
  await expect(page.getByText('Imported fixture', { exact: true })).not.toBeVisible();
});

test('a reloaded interface reconnects to the host-owned import and can cancel it', async ({ page }) => {
  await page.addInitScript(() => {
    let cancelled = false;
    const status = () => ({ operationId: '11111111-1111-4111-8111-111111111111', controlId: '22222222-2222-4222-8222-222222222222', phase: cancelled ? 'cancelled' : 'copying', copiedBytes: 0, totalBytes: 0, progress: 0.25, cancelRequested: cancelled });
    Object.defineProperty(window, '__TAURI_INTERNALS__', { configurable: true, value: { invoke: async (command: string) => {
      if (command === 'get_workspace') return { folders: [], meetings: [], notes: [], capabilities: { library: true, import: true, recording: false, calendar: false, assistant: false, cards: false, tasks: false } };
      if (command === 'import_status') return status();
      if (command === 'cancel_import') { cancelled = true; return status(); }
      throw { code: 'unsupported_operation' };
    } } });
  });
  await page.goto('/');
  const dialog = page.getByRole('dialog', { name: 'Choose or import a recording…' });
  await expect(dialog.getByRole('progressbar')).toBeVisible();
  await expect(dialog.getByRole('progressbar')).toHaveAttribute('value', '0.25');
  await page.reload();
  await expect(dialog.getByRole('progressbar')).toHaveAttribute('value', '0.25');
  await dialog.getByRole('button', { name: 'Cancel', exact: true }).click();
  await expect(dialog).not.toBeVisible();
  await expect(page.getByRole('heading', { name: 'No meetings here yet', exact: true })).toBeVisible();
});

test('saved imports remain interrupted after reload until an explicit resume', async ({ page }) => {
  await page.addInitScript(() => {
    const jobId = '33333333-3333-4333-8333-333333333333';
    const operationId = '44444444-4444-4444-8444-444444444444';
    const complete = () => sessionStorage.getItem('import-resumed') === '1';
    const meeting = () => ({ id: operationId, title: 'Recovered import', startedAt: null, durationSeconds: null, folderId: null, hasTranscript: false, hasSummary: false });
    Object.defineProperty(window, '__TAURI_INTERNALS__', { configurable: true, value: { invoke: async (command: string, args: Record<string, unknown>) => {
      if (command === 'get_workspace') return { folders: [], notes: [], meetings: complete() ? [meeting()] : [], capabilities: { library: true, import: true, recording: false, calendar: false, assistant: false, cards: false, tasks: false } };
      if (command === 'import_status') return { operationId: null, controlId: null, phase: 'idle', copiedBytes: 0, totalBytes: 0, progress: null, cancelRequested: false };
      if (command === 'import_history') return { jobs: [{ jobId, operationId, state: complete() ? 'succeeded' : 'interrupted', attempt: complete() ? 2 : 1, progress: complete() ? 1 : 0.4, cancelRequested: false }], total: 1, hasMore: false };
      if (command === 'resume_import') {
        if (args.jobId !== jobId || args.expectedAttempt !== 1 || Object.keys(args).length !== 2) throw { code: 'invalid_request' };
        sessionStorage.setItem('import-resumed', '1'); return meeting();
      }
      if (command === 'get_meeting') return { meeting: meeting(), notes: [], transcript: [], summary: null };
      throw { code: 'unsupported_operation' };
    } } });
  });
  await page.goto('/');
  await expect(page.getByRole('button', { name: 'Import history', exact: true })).toBeVisible();
  await page.reload();
  expect(await page.evaluate(() => sessionStorage.getItem('import-resumed'))).toBeNull();
  await page.getByRole('button', { name: 'Import history', exact: true }).click();
  const history = page.getByRole('dialog', { name: 'Import history', exact: true });
  await expect(history.getByText('Interrupted · Attempt 1')).toBeVisible();
  await page.screenshot({ path: '../.build/import-history.png' });
  await history.getByRole('button', { name: 'Resume import', exact: true }).click();
  await expect(page.getByRole('button', { name: /Recovered import/ })).toBeVisible();
  await page.getByRole('button', { name: 'Import history', exact: true }).click();
  await expect(history.getByText('Completed · Attempt 2')).toBeVisible();
  await expect(history.getByRole('button', { name: 'Resume import', exact: true })).toHaveCount(0);
});

test('import history failures stay visible and queued cancellation uses the observed attempt', async ({ page }) => {
  await page.addInitScript(() => {
    let available = false;
    let cancelled = false;
    Object.defineProperty(window, '__TAURI_INTERNALS__', { configurable: true, value: { invoke: async (command: string, args: Record<string, unknown>) => {
      if (command === 'get_workspace') return { folders: [], notes: [], meetings: [], capabilities: { library: true, import: true, recording: false, calendar: false, assistant: false, cards: false, tasks: false } };
      if (command === 'import_status') return { phase: 'idle', operationId: null, controlId: null, copiedBytes: 0, totalBytes: 0, cancelRequested: false };
      if (command === 'import_history') {
        if (!available) { throw { code: 'busy' }; }
        return { jobs: [{ jobId: '55555555-5555-4555-8555-555555555555', operationId: '66666666-6666-4666-8666-666666666666', state: cancelled ? 'cancelled' : 'queued', attempt: 0, progress: 0, cancelRequested: false }], total: 1, hasMore: false };
      }
      if (command === 'test_enable_history') { available = true; return null; }
      if (command === 'cancel_queued_import') {
        if (args.expectedAttempt !== 0 || args.jobId !== '55555555-5555-4555-8555-555555555555') throw { code: 'conflict' };
        cancelled = true; return null;
      }
      throw { code: 'unsupported_operation' };
    } } });
  });
  await page.goto('/');
  await page.getByRole('button', { name: 'Import history', exact: true }).click();
  const history = page.getByRole('dialog', { name: 'Import history', exact: true });
  await expect(history.getByRole('alert')).toContainText('Could not load import history');
  await expect(history.getByText('No imports yet.', { exact: true })).toHaveCount(0);
  await page.evaluate(() => (window as unknown as { __TAURI_INTERNALS__: { invoke(command: string): Promise<unknown> } }).__TAURI_INTERNALS__.invoke('test_enable_history'));
  await history.getByRole('button', { name: 'Refresh imports', exact: true }).click();
  await expect(history.getByText('Queued · Attempt 0')).toBeVisible();
  await history.getByRole('button', { name: 'Cancel', exact: true }).click();
  await expect(history.getByText('Cancelled · Attempt 0')).toBeVisible();
});

test('import history loads older pages, retains rows after a page error and resumes an old attempt', async ({ page }) => {
  await page.addInitScript(() => {
    const id = (index: number) => `00000000-0000-4000-8000-${String(index).padStart(12, '0')}`;
    const cursor = { createdAt: 2, id: id(2) };
    let failNextPage = true;
    let resumed = false;
    const row = (index: number) => ({ jobId: id(index), operationId: id(index + 1000), state: index === 1 ? 'interrupted' : 'succeeded', attempt: 1, progress: index === 1 ? 0.4 : 1, cancelRequested: false });
    const meeting = () => ({ id: id(1001), title: 'Old import resumed', startedAt: null, durationSeconds: null, folderId: null, hasTranscript: false, hasSummary: false });
    Object.defineProperty(window, '__TAURI_INTERNALS__', { configurable: true, value: { invoke: async (command: string, args: Record<string, unknown>) => {
      if (command === 'get_workspace') return { folders: [], notes: [], meetings: resumed ? [meeting()] : [], capabilities: { library: true, import: true, recording: false, calendar: false, assistant: false, cards: false, tasks: false } };
      if (command === 'import_status') return { phase: 'idle', operationId: null, controlId: null, copiedBytes: 0, totalBytes: 0, progress: null, cancelRequested: false };
      if (command === 'import_history') {
        if (!args.after) return { jobs: Array.from({ length: 50 }, (_, index) => row(51 - index)), total: 51, hasMore: true, nextCursor: cursor };
        if (JSON.stringify(args.after) !== JSON.stringify(cursor)) throw { code: 'invalid_request' };
        if (failNextPage) { failNextPage = false; throw { code: 'busy' }; }
        return { jobs: [row(1)], total: 51, hasMore: false, nextCursor: null };
      }
      if (command === 'resume_import') {
        if (args.jobId !== id(1) || args.expectedAttempt !== 1) throw { code: 'conflict' };
        resumed = true; return meeting();
      }
      if (command === 'get_meeting') return { meeting: meeting(), notes: [], transcript: [], summary: null };
      throw { code: 'unsupported_operation' };
    } } });
  });
  await page.goto('/');
  await page.getByRole('button', { name: 'Import history', exact: true }).click();
  const history = page.getByRole('dialog', { name: 'Import history', exact: true });
  await expect(history.getByRole('listitem')).toHaveCount(50);
  await history.getByRole('button', { name: 'Load more imports', exact: true }).click();
  await expect(history.getByRole('alert')).toBeVisible();
  await expect(history.getByRole('listitem')).toHaveCount(50);
  await history.getByRole('button', { name: 'Load more imports', exact: true }).click();
  await expect(history.getByRole('listitem')).toHaveCount(51);
  await expect(history.getByRole('button', { name: 'Load more imports', exact: true })).toHaveCount(0);
  await history.getByRole('button', { name: 'Refresh imports', exact: true }).click();
  await expect(history.getByRole('listitem')).toHaveCount(50);
  await history.getByRole('button', { name: 'Load more imports', exact: true }).click();
  await expect(history.getByRole('listitem')).toHaveCount(51);
  await history.getByRole('listitem').last().getByRole('button', { name: 'Resume import', exact: true }).click();
  await expect(page.getByRole('button', { name: /Old import resumed/ })).toBeVisible();
});

test('saved capture recovery is available without a physical recording backend', async ({ page }) => {
  await page.addInitScript(() => {
    let recovered = false;
    let maintenanceBusy = false;
    const sessionId = '77777777-7777-4777-8777-777777777777';
    const meeting = () => ({ id: sessionId, title: 'Recovered capture', startedAt: null, durationSeconds: null, folderId: null, hasTranscript: false, hasSummary: false });
    Object.defineProperty(window, '__TAURI_INTERNALS__', { configurable: true, value: { invoke: async (command: string, args: Record<string, unknown>) => {
      if (command === 'get_workspace') return { folders: [], notes: [], meetings: recovered ? [meeting()] : [], capabilities: { library: true, import: true, recording: false, recordingRecovery: true, calendar: false, assistant: false, cards: false, tasks: false } };
      if (command === 'import_status') return { phase: 'idle', operationId: null, controlId: null, copiedBytes: 0, totalBytes: 0, progress: null, cancelRequested: false };
      if (command === 'import_history' || command === 'recoverable_recordings') {
        if (maintenanceBusy) throw { code: 'busy' };
        maintenanceBusy = true; await new Promise(resolve => setTimeout(resolve, 30)); maintenanceBusy = false;
        return command === 'import_history' ? { jobs: [], total: 0, hasMore: false, nextCursor: null } : recovered ? [] : [{ sessionId, bytes: 1048576 }];
      }
      if (command === 'recover_recording') {
        if (args.sessionId !== sessionId || Object.keys(args).length !== 1) throw { code: 'invalid_request' };
        await new Promise(resolve => setTimeout(resolve, 200)); recovered = true; return { meeting: meeting(), interrupted: true };
      }
      if (command === 'recording_status' || command === 'start_recording') throw { code: 'unsupported_platform' };
      throw { code: 'unsupported_operation' };
    } } });
  });
  await page.goto('/');
  await expect(page.getByRole('button', { name: 'Record meeting', exact: true })).toHaveCount(0);
  await page.getByRole('button', { name: 'Recover recordings (1)', exact: true }).click();
  const dialog = page.getByRole('dialog', { name: 'Recover recordings', exact: true });
  await dialog.getByRole('button', { name: 'Recover', exact: true }).click();
  await expect(page.getByText('Saving recording…', { exact: true })).toBeVisible();
  await expect(dialog).not.toBeVisible();
  await expect(page.getByRole('button', { name: /Recovered capture/ })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Recover recordings (1)', exact: true })).toHaveCount(0);
});

test('recording modes follow the backend capability without a system-audio fallback', async ({ page }) => {
  await page.addInitScript(() => {
    let active = false;
    Object.defineProperty(window, '__TAURI_INTERNALS__', { configurable: true, value: { invoke: async (command: string, args: Record<string, unknown>) => {
      if (command === 'get_workspace') return { folders: [], notes: [], meetings: [], capabilities: { library: true, import: true, recording: true, recordingRecovery: true, recordingModes: ['microphone'], calendar: false, assistant: false, cards: false, tasks: false } };
      if (command === 'import_status') return { phase: 'idle', operationId: null, controlId: null, copiedBytes: 0, totalBytes: 0, progress: null, cancelRequested: false };
      if (command === 'import_history') return { jobs: [], total: 0, hasMore: false, nextCursor: null };
      if (command === 'recoverable_recordings') return [];
      if (command === 'recording_status') return { sessionId: active ? '88888888-8888-4888-8888-888888888888' : null, phase: active ? 'recording' : 'idle', mode: active ? 'microphone' : null, elapsedMs: 0, warning: null };
      if (command === 'start_recording') {
        if (args.mode !== 'microphone') throw { code: 'unsupported_mode' };
        active = true; return { sessionId: '88888888-8888-4888-8888-888888888888', phase: 'recording', mode: 'microphone', elapsedMs: 0, warning: null };
      }
      throw { code: 'unsupported_operation' };
    } } });
  });
  await page.goto('/');
  await page.getByRole('button', { name: 'Record meeting', exact: true }).click();
  const dialog = page.getByRole('dialog', { name: 'Record meeting', exact: true });
  await expect(dialog.getByLabel('Audio', { exact: true })).toHaveValue('microphone');
  await expect(dialog.getByRole('option', { name: 'Microphone and system audio', exact: true })).toHaveCount(0);
  await dialog.getByRole('button', { name: 'Start recording', exact: true }).click();
  await expect(page.getByRole('button', { name: /Stop and save/ })).toBeVisible();
  await expect(dialog).not.toBeVisible();
});

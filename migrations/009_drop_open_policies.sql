-- 009：拿掉舊的「任何人都能寫」規則（已在 Supabase 執行），只留下「登入且有名字才能寫」
drop policy if exists "open insert" on public.songs;
drop policy if exists "open update" on public.songs;
drop policy if exists "open delete" on public.songs;
drop policy if exists "open batches" on public.import_batches;

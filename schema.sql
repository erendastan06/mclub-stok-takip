-- =====================================================================
-- MCLUB mağaza stok takip — Supabase / PostgreSQL şeması
-- Supabase panelinde: SQL Editor > New query > bu dosyanın tamamını yapıştır > Run
-- Dosya tekrar çalıştırılabilir (create if not exists / create or replace).
-- En altta: kendi e-posta adresini yetkili listesine ekleyen satır var.
-- =====================================================================

-- ---------- Yetki ----------
create table if not exists yetkili (
  email text primary key
);
alter table yetkili enable row level security;  -- politika yok: yalnız aşağıdaki fonksiyon okur

create or replace function yetkili_mi() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from yetkili
    where lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
  );
$$;

-- ---------- Tablolar ----------
create table if not exists magaza (
  ad         text primary key,                 -- stok dosyasındaki kolon adı
  tur        text not null default 'magaza' check (tur in ('magaza','online')),
  sira       int,                              -- stok dosyasındaki kolon sırası
  aktif      boolean not null default true,
  olusturma  timestamptz not null default now()
);

-- Satış dosyasındaki mağaza adları stok dosyasındakinden farklıysa buradan eşlenir.
-- tur: magaza (hedef = magaza.ad), online, haric (hesaba katma), bilinmiyor (henüz karar verilmedi)
create table if not exists magaza_eslesme (
  kaynak_ad  text primary key,
  hedef      text references magaza(ad) on update cascade on delete set null,
  tur        text not null default 'bilinmiyor' check (tur in ('magaza','online','haric','bilinmiyor')),
  guncelleme timestamptz not null default now()
);

create table if not exists urun (
  sk              text primary key,              -- satış dosyasındaki "Stok Kodu" ile aynı
  kod             text,
  barkod          text,
  marka           text,
  ad              text,
  fiyat           numeric,
  online          text,
  pazaryeri       text,
  depo_stok       numeric not null default 0,    -- stok dosyasındaki STOK kolonu (depo varsayıldı)
  magaza_toplam   numeric not null default 0,    -- stok dosyasındaki magazalar kolonu
  stok_dosyasinda boolean not null default false,-- son stok dosyasında var mı
  guncelleme      timestamptz not null default now()
);

create table if not exists satis_gunluk (
  tarih          date    not null,
  kaynak_magaza  text    not null,               -- satış dosyasındaki mağaza adı, olduğu gibi
  sk             text    not null,
  adet           numeric not null,
  ciro           numeric not null,
  yukleme        timestamptz not null default now(),
  primary key (tarih, kaynak_magaza, sk)
);
create index if not exists satis_gunluk_sk on satis_gunluk (sk);
create index if not exists satis_gunluk_tarih on satis_gunluk (tarih);

create table if not exists stok_guncel (
  magaza  text not null references magaza(ad) on update cascade on delete cascade,
  sk      text not null,
  adet    numeric not null,
  aktif   char(1) not null default '-',           -- 1 = Aktif, 0 = Pasif, - = bilinmiyor
  primary key (magaza, sk)
);

-- Günlük stok fotoğrafı (yalnız sıfır olmayan satırlar). Eski günler ayar.stok_gecmis_gun'den sonra silinir;
-- tam geçmiş Drive'daki ham dosyalarda durur.
create table if not exists stok_anlik (
  tarih   date    not null,
  magaza  text    not null,
  sk      text    not null,
  adet    numeric not null,
  primary key (tarih, magaza, sk)
);

create table if not exists ayar (
  anahtar text primary key,
  deger   jsonb not null
);
insert into ayar values
  ('esikler', '{"pen":30,"kri":7,"hed":21,"faz":45,"min":1,"kay":"magaza"}'),
  ('stok_gecmis_gun', '90')
on conflict (anahtar) do nothing;

create table if not exists yukleme_log (
  id        bigserial primary key,
  zaman     timestamptz not null default now(),
  tur       text not null,          -- satis | stok
  aciklama  text,
  satir     int,
  kaynak    text                    -- aktarici | web
);

-- ---------- Satır düzeyinde güvenlik: yalnız yetkili e-posta okur/yazar ----------
do $$
declare t text;
begin
  foreach t in array array['magaza','magaza_eslesme','urun','satis_gunluk','stok_guncel','stok_anlik','ayar','yukleme_log'] loop
    execute format('alter table %I enable row level security', t);
    execute format('drop policy if exists yetkili_hepsi on %I', t);
    execute format('create policy yetkili_hepsi on %I for all to authenticated using (yetkili_mi()) with check (yetkili_mi())', t);
  end loop;
end $$;

-- ---------- Görünümler ----------
-- Satışlar, mağaza eşleştirmesi uygulanmış hâliyle
create or replace view v_satis with (security_invoker = true) as
select s.tarih, s.kaynak_magaza, s.sk, s.adet, s.ciro,
       case when m.ad is not null then m.ad
            when e.tur = 'magaza' then e.hedef end                    as magaza,
       case when m.ad is not null then m.tur
            when e.tur = 'magaza' and e.hedef is not null then 'magaza'
            when e.tur = 'online' then 'online'
            when e.tur = 'haric' then 'haric'
            else 'bilinmiyor' end                                      as kanal
from satis_gunluk s
left join magaza m on m.ad = s.kaynak_magaza
left join magaza_eslesme e on e.kaynak_ad = s.kaynak_magaza;

create or replace view v_aylik_satis with (security_invoker = true) as
select date_trunc('month', tarih)::date as ay, coalesce(magaza, kaynak_magaza) as magaza, kanal,
       sum(adet) as adet, round(sum(ciro), 2) as ciro
from v_satis group by 1, 2, 3;

-- Mağaza x ürün: son 1/7/14/30 gün satış (son satış günü referans alınır)
create or replace view v_hiz with (security_invoker = true) as
with ref as (select max(tarih) as bit from satis_gunluk)
select v.magaza, v.sk,
       sum(v.adet) filter (where v.tarih =  ref.bit)       as q1,
       sum(v.adet) filter (where v.tarih >  ref.bit - 7)   as q7,
       sum(v.adet) filter (where v.tarih >  ref.bit - 14)  as q14,
       sum(v.adet) filter (where v.tarih >  ref.bit - 30)  as q30,
       sum(v.ciro) filter (where v.tarih >  ref.bit - 30)  as c30
from v_satis v, ref
where v.kanal = 'magaza' and v.tarih > ref.bit - 30
group by v.magaza, v.sk;

-- Mağaza x ürün stok yeter gün, durum, takviye ihtiyacı ve verilebilir fazla
create or replace view v_stok_gun with (security_invoker = true) as
with e as (select deger from ayar where anahtar = 'esikler'),
p as (
  select coalesce((deger->>'pen')::int, 30) pen, coalesce((deger->>'kri')::numeric, 7) kri,
         coalesce((deger->>'hed')::numeric, 21) hed, coalesce((deger->>'faz')::numeric, 45) faz,
         coalesce((deger->>'min')::numeric, 1) mn
  from e union all select 30, 7, 21, 45, 1 where not exists (select 1 from e) limit 1
),
b as (
  select coalesce(s.magaza, h.magaza) magaza, coalesce(s.sk, h.sk) sk,
         coalesce(s.adet, 0) stok, coalesce(s.aktif, '-') aktif,
         coalesce(h.q1, 0) q1, coalesce(h.q7, 0) q7, coalesce(h.q30, 0) q30, coalesce(h.c30, 0) c30,
         coalesce(case p.pen when 7 then h.q7 when 14 then h.q14 else h.q30 end, 0) / p.pen hiz,
         p.*
  from stok_guncel s
  full join v_hiz h on h.magaza = s.magaza and h.sk = s.sk
  cross join p
  where coalesce(s.adet, 0) <> 0 or coalesce(h.q30, 0) <> 0
),
c as (
  select b.*, greatest(b.stok, 0) sp,
         case when b.hiz > 0 then greatest(b.stok, 0) / b.hiz end yeter_gun
  from b join urun u on u.sk = b.sk and u.stok_dosyasinda
),
d as (
  select c.*,
         case when hiz = 0 then 'satis_yok'
              when yeter_gun < kri then case when sp <= 0 then 'tukendi' else 'kritik' end
              when yeter_gun < hed then 'yakinda'
              when yeter_gun > faz then 'fazla'
              else 'iyi' end durum
  from c
)
select d.magaza, d.sk, u.marka, u.ad, u.kod, d.stok, d.aktif, d.q1, d.q7, d.q30, d.c30,
       round(d.hiz, 3) hiz, round(d.yeter_gun, 1) yeter_gun, d.durum,
       case when d.durum in ('kritik','tukendi') then greatest(0, ceil(d.hed * d.hiz - d.sp)) else 0 end ihtiyac,
       case when d.durum in ('fazla','satis_yok') then greatest(0, floor(d.sp - greatest(d.mn, ceil(d.hed * d.hiz)))) else 0 end verebilir
from d join urun u on u.sk = d.sk;

-- Transfer önerisi: her ürün için kritik mağazalara, fazlası olan mağazalardan (sonra depodan) dağıtım.
-- select * from fn_transfer_onerileri();
create or replace function fn_transfer_onerileri()
returns table (sk text, urun text, gonderen text, alan text, adet numeric, kaynak text)
language plpgsql volatile security invoker set search_path = public as $$
declare
  r record; d record; ihtiyac numeric; x numeric; dep numeric; once_depo boolean;
begin
  select coalesce((select deger->>'kay' from ayar where anahtar = 'esikler'), 'magaza') = 'depo' into once_depo;
  create temp table if not exists _don (sk text, magaza text, kalan numeric) on commit drop;
  create temp table if not exists _dep (sk text primary key, kalan numeric) on commit drop;
  truncate _don; truncate _dep;
  insert into _don select v.sk, v.magaza, v.verebilir from v_stok_gun v where v.verebilir > 0;
  insert into _dep select u.sk, greatest(u.depo_stok, 0) from urun u where u.depo_stok > 0;
  for r in select v.* from v_stok_gun v where v.ihtiyac > 0 order by v.sk, v.yeter_gun nulls first, v.hiz desc loop
    ihtiyac := r.ihtiyac;
    if once_depo then
      select kalan into dep from _dep where _dep.sk = r.sk;
      x := least(ihtiyac, coalesce(dep, 0));
      if x > 0 then
        update _dep set kalan = kalan - x where _dep.sk = r.sk; ihtiyac := ihtiyac - x;
        sk := r.sk; urun := coalesce(r.marka || ' · ', '') || r.ad; gonderen := 'DEPO'; alan := r.magaza; adet := x; kaynak := 'depo'; return next;
      end if;
    end if;
    for d in select * from _don where _don.sk = r.sk and kalan > 0 order by kalan desc loop
      exit when ihtiyac <= 0;
      x := least(ihtiyac, d.kalan);
      update _don set kalan = kalan - x where _don.sk = d.sk and _don.magaza = d.magaza;
      ihtiyac := ihtiyac - x;
      sk := r.sk; urun := coalesce(r.marka || ' · ', '') || r.ad; gonderen := d.magaza; alan := r.magaza; adet := x; kaynak := 'transfer'; return next;
    end loop;
    if not once_depo and ihtiyac > 0 then
      select kalan into dep from _dep where _dep.sk = r.sk;
      x := least(ihtiyac, coalesce(dep, 0));
      if x > 0 then
        update _dep set kalan = kalan - x where _dep.sk = r.sk; ihtiyac := ihtiyac - x;
        sk := r.sk; urun := coalesce(r.marka || ' · ', '') || r.ad; gonderen := 'DEPO'; alan := r.magaza; adet := x; kaynak := 'depo'; return next;
      end if;
    end if;
    if ihtiyac > 0 then
      sk := r.sk; urun := coalesce(r.marka || ' · ', '') || r.ad; gonderen := null; alan := r.magaza; adet := ihtiyac; kaynak := 'eksik'; return next;
    end if;
  end loop;
end $$;

-- ---------- Yükleme fonksiyonları (aktarıcı ve web uygulaması kullanır) ----------
-- Bir günün satışlarını tamamen değiştirir (aynı gün tekrar yüklenirse çift sayılmaz).
-- p_satirlar: [[kaynak_magaza, sk, adet, ciro, marka, urun_adi], ...]
create or replace function fn_satis_gun_yukle(p_tarih date, p_satirlar jsonb, p_kaynak text default 'aktarici')
returns int language plpgsql security invoker set search_path = public as $$
declare n int;
begin
  if not yetkili_mi() and current_user not in ('postgres','service_role') then raise exception 'yetki yok'; end if;
  delete from satis_gunluk where tarih = p_tarih;
  insert into satis_gunluk (tarih, kaynak_magaza, sk, adet, ciro)
  select p_tarih, trim(x->>0), trim(x->>1), sum((x->>2)::numeric), round(sum((x->>3)::numeric), 2)
  from jsonb_array_elements(coalesce(p_satirlar, '[]')) x
  where coalesce(trim(x->>1), '') <> ''
  group by trim(x->>0), trim(x->>1);
  get diagnostics n = row_count;
  insert into urun (sk, marka, ad)
  select distinct on (trim(x->>1)) trim(x->>1), x->>4, x->>5
  from jsonb_array_elements(coalesce(p_satirlar, '[]')) x where coalesce(trim(x->>1), '') <> ''
  on conflict (sk) do nothing;
  insert into magaza_eslesme (kaynak_ad)
  select distinct trim(x->>0) from jsonb_array_elements(coalesce(p_satirlar, '[]')) x
  where not exists (select 1 from magaza m where m.ad = trim(x->>0))
  on conflict (kaynak_ad) do nothing;
  insert into yukleme_log (tur, aciklama, satir, kaynak) values ('satis', p_tarih::text, n, p_kaynak);
  return n;
end $$;

-- Stok dosyasını parça parça yükler. İlk parçada (p_parca = 0) eski güncel stok temizlenir.
-- p_magazalar: ["Palladium", ...] (dosyadaki sıra), p_urunler: [[sk,kod,barkod,marka,ad,fiyat,online,pazaryeri,depo,magaza_toplam],...]
-- p_stok: [[magaza, sk, adet, aktif], ...]
create or replace function fn_stok_yukle(p_tarih date, p_parca int, p_son boolean, p_magazalar jsonb,
                                         p_urunler jsonb, p_stok jsonb, p_kaynak text default 'aktarici')
returns int language plpgsql security invoker set search_path = public as $$
declare n int; gun int;
begin
  if not yetkili_mi() and current_user not in ('postgres','service_role') then raise exception 'yetki yok'; end if;
  if p_parca = 0 then
    insert into magaza (ad, tur, sira)
    select value #>> '{}', 'magaza', ordinality::int from jsonb_array_elements(p_magazalar) with ordinality
    on conflict (ad) do update set sira = excluded.sira, aktif = true;
    update magaza set aktif = false where tur = 'magaza' and ad not in (select value #>> '{}' from jsonb_array_elements(p_magazalar));
    delete from stok_guncel;
    delete from stok_anlik where tarih = p_tarih;
    update urun set stok_dosyasinda = false where stok_dosyasinda;
  end if;
  insert into urun (sk, kod, barkod, marka, ad, fiyat, online, pazaryeri, depo_stok, magaza_toplam, stok_dosyasinda, guncelleme)
  select x->>0, x->>1, x->>2, x->>3, x->>4, (x->>5)::numeric, x->>6, x->>7, coalesce((x->>8)::numeric, 0), coalesce((x->>9)::numeric, 0), true, now()
  from jsonb_array_elements(coalesce(p_urunler, '[]')) x
  on conflict (sk) do update set kod = excluded.kod, barkod = excluded.barkod, marka = excluded.marka, ad = excluded.ad,
    fiyat = excluded.fiyat, online = excluded.online, pazaryeri = excluded.pazaryeri, depo_stok = excluded.depo_stok,
    magaza_toplam = excluded.magaza_toplam, stok_dosyasinda = true, guncelleme = now();
  insert into stok_guncel (magaza, sk, adet, aktif)
  select x->>0, x->>1, (x->>2)::numeric, coalesce(nullif(x->>3, ''), '-')
  from jsonb_array_elements(coalesce(p_stok, '[]')) x
  on conflict (magaza, sk) do update set adet = excluded.adet, aktif = excluded.aktif;
  get diagnostics n = row_count;
  insert into stok_anlik (tarih, magaza, sk, adet)
  select p_tarih, x->>0, x->>1, (x->>2)::numeric from jsonb_array_elements(coalesce(p_stok, '[]')) x
  where (x->>2)::numeric <> 0
  on conflict do nothing;
  if p_son then
    select coalesce((select (deger #>> '{}')::int from ayar where anahtar = 'stok_gecmis_gun'), 90) into gun;
    delete from stok_anlik where tarih < p_tarih - gun;
    insert into yukleme_log (tur, aciklama, satir, kaynak)
      values ('stok', p_tarih::text, (select count(*) from stok_guncel), p_kaynak);
  end if;
  return n;
end $$;

-- ---------- Web uygulamasının tek seferde okuduğu paket ----------
-- Son p_gun günün satış detayı, güncel stok, ürünler, eşleştirme ve p_ozet_gun günlük mağaza özeti.
create or replace function fn_panel_verisi(p_gun int default 35, p_ozet_gun int default 400)
returns jsonb language sql stable security invoker set search_path = public as $$
with ref as (select max(tarih) bit from satis_gunluk),
win as (select s.* from satis_gunluk s, ref where s.tarih > ref.bit - p_gun),
mags as (select ad, (row_number() over (order by sira nulls last, ad) - 1)::int i from magaza where tur = 'magaza' and aktif),
gun as (select tarih, (row_number() over (order by tarih) - 1)::int i from (select distinct tarih from win) g),
sm as (select kaynak_magaza, (row_number() over (order by kaynak_magaza) - 1)::int i from (select distinct kaynak_magaza from win) k),
sks as (
  select sk from urun where stok_dosyasinda and (depo_stok <> 0 or exists (select 1 from stok_guncel g where g.sk = urun.sk and (g.adet <> 0 or g.aktif = '1')))
  union select distinct sk from win
),
stk as (
  select u.sk,
         jsonb_agg(coalesce(g.adet, 0) order by m.i) q,
         string_agg(coalesce(g.aktif, '-'), '' order by m.i) a
  from urun u join sks using (sk) cross join mags m
  left join stok_guncel g on g.sk = u.sk and g.magaza = m.ad
  where u.stok_dosyasinda
  group by u.sk
),
oz as (
  select s.tarih, jsonb_object_agg(s.kaynak_magaza, jsonb_build_array(s.adet, s.ciro)) o
  from (select tarih, kaynak_magaza, sum(adet) adet, round(sum(ciro), 2) ciro
        from satis_gunluk, ref where tarih > ref.bit - p_ozet_gun group by 1, 2) s
  group by s.tarih
)
select jsonb_build_object(
  'olusturma', coalesce((select max(zaman) from yukleme_log), now()),
  'not', '',
  'satisIlk', (select min(tarih) from gun),
  'satisSon', (select max(tarih) from gun),
  'magazalar', coalesce((select jsonb_agg(ad order by i) from mags), '[]'),
  'gunler', coalesce((select jsonb_agg(tarih order by i) from gun), '[]'),
  'satisMagaza', coalesce((select jsonb_agg(kaynak_magaza order by i) from sm), '[]'),
  'urunler', coalesce((select jsonb_agg(jsonb_build_array(u.sk, coalesce(u.kod,''), coalesce(u.barkod,''), coalesce(u.marka,''), coalesce(u.ad,''),
                          coalesce(u.fiyat,0), u.depo_stok, coalesce(u.online,''), coalesce(u.pazaryeri,''), u.magaza_toplam))
                       from urun u join sks using (sk)), '[]'),
  'stok', coalesce((select jsonb_object_agg(sk, q) from stk), '{}'),
  'aktif', coalesce((select jsonb_object_agg(sk, a) from stk), '{}'),
  'satis', coalesce((select jsonb_agg(jsonb_build_array(g.i, m.i, w.sk, w.adet, w.ciro))
                     from win w join gun g using (tarih) join sm m using (kaynak_magaza)), '[]'),
  'adlar', '{}'::jsonb,
  'eslesme', jsonb_build_object(
     'magaza', coalesce((select jsonb_object_agg(kaynak_ad, hedef) from magaza_eslesme where tur = 'magaza' and hedef is not null), '{}'),
     'online', coalesce((select jsonb_agg(kaynak_ad) from magaza_eslesme where tur = 'online'), '[]'),
     'bekleyen', coalesce((select jsonb_agg(kaynak_ad) from magaza_eslesme where tur = 'bilinmiyor'), '[]')),
  'esikler', (select deger from ayar where anahtar = 'esikler'),
  'gunOzet', coalesce((select jsonb_object_agg(tarih, o) from oz), '{}')
);
$$;

-- Başlangıç eşleştirmeleri (Eren'in onayı beklenenler 'bilinmiyor' olarak gelir; uygulamadan değiştirilebilir)
insert into magaza_eslesme (kaynak_ad, tur) values
  ('mclub.com.tr','online'), ('Trendyol','online'), ('Hepsi Burada','online'),
  ('Pazarama','online'), ('N11','online'), ('Amazon','online')
on conflict (kaynak_ad) do nothing;

grant execute on function fn_panel_verisi(int, int), fn_satis_gun_yukle(date, jsonb, text),
  fn_stok_yukle(date, int, boolean, jsonb, jsonb, jsonb, text), fn_transfer_onerileri() to authenticated;
revoke execute on function fn_panel_verisi(int, int), fn_satis_gun_yukle(date, jsonb, text),
  fn_stok_yukle(date, int, boolean, jsonb, jsonb, jsonb, text), fn_transfer_onerileri() from anon, public;

-- ---------- KENDİ E-POSTANI EKLE (bir kez) ----------
-- Aşağıdaki adresi Supabase'de giriş yapacağın e-postayla değiştirip çalıştır:
-- insert into yetkili values ('ornek@eposta.com') on conflict do nothing;

-- ---------- Ham dosya yedeği (Supabase Storage, gizli kova) ----------
insert into storage.buckets (id, name, public) values ('ham', 'ham', false) on conflict (id) do nothing;
drop policy if exists ham_yetkili on storage.objects;
create policy ham_yetkili on storage.objects for all to authenticated
  using (bucket_id = 'ham' and public.yetkili_mi()) with check (bucket_id = 'ham' and public.yetkili_mi());

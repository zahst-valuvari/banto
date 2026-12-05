-- Banto 0195_member_login_known: ログインのメールの文を、はじめての方（会員登録）と 2 回目以降の方（ログイン）で分ける。前方専用。
--
-- member_login_start の返り値に known（このショップにこのアドレスの会員がもういるか）を足す。ほかは 0090 と同じ。
-- known を使うのはメールの件名・本文だけ。ログインの画面とヘッドレス API の応答は今までどおり同じにする
-- （会員がいるかを送った人に教えない。メールはそのアドレスの持ち主にだけ届くので、本人に「会員登録」か「ログイン」かを伝えてよい）。
-- 当てる前の DB は known を返さないので、今までどおりの文（ログインのコード）で送る。

create or replace function member_login_start(p_shop_id uuid, p_email text, p_code_hash text, p_link_hash text, p_ip_hash text, p_return_to text, p_ttl_seconds integer default 900)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_from text;
  v_id uuid;
  v_limited boolean := false;
  v_dest_day integer;
  v_known boolean;
begin
  if auth.role() is distinct from 'service_role' then
    raise exception 'member_login_start: service_role only' using errcode = '42501';
  end if;
  if length(v_email) > 254 or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid_email'; end if;
  if not exists (select 1 from shops where id = p_shop_id and coalesce(settings->>'members_enabled', 'false') = 'true') then
    raise exception 'members_disabled';
  end if;
  select nullif(btrim(e.settings->>'from'), '') into v_from
    from hook_endpoints e
   where e.shop_id = p_shop_id and e.enabled and e.url = 'https://banto.invalid/plugins/email_resend'
   limit 1;
  if v_from is null then raise exception 'mail_not_configured'; end if;

  perform pg_advisory_xact_lock(hashtextextended('member_login|' || p_shop_id::text || '|' || v_email, 0));
  -- 宛先ごと: 1 日 30 通（メール爆撃の上限）
  select count(*) into v_dest_day from member_login_challenges where shop_id = p_shop_id and email = v_email and created_at > now() - interval '1 day';
  if p_ip_hash is not null then
    -- 同じ IP から同じアドレスへ: 15 分に 3 回・1 日 10 回（他人が被害者の枠を使い切れないように、IP ごとに分ける）
    v_limited := (select count(*) from member_login_challenges where shop_id = p_shop_id and email = v_email and ip_hash = p_ip_hash and created_at > now() - interval '15 minutes') >= 3
              or (select count(*) from member_login_challenges where shop_id = p_shop_id and email = v_email and ip_hash = p_ip_hash and created_at > now() - interval '1 day') >= 10
              -- 同じ IP から誰へでも: 1 時間に 30 回（0033: settings.members_login_limits.per_ip_per_hour。中継する構成では中継元の宣言のほうを使う）
              or (select count(*) from member_login_challenges where shop_id = p_shop_id and ip_hash = p_ip_hash and created_at > now() - interval '1 hour')
                 >= banto_shop_limit(p_shop_id, 'members_login_limits', 'per_ip_per_hour', 30);
    -- 宛先の 1 日の枠（30 通）が埋まっていても、この宛先にまだ出していない IP からの最初の 1 通は通す（宛先ごと 1 日 5 通まで）。
    -- 他人が 3 つの IP で枠を使い切っても、本人の端末（別の IP）からは入れる
    if not v_limited and v_dest_day >= 30 then
      v_limited := v_dest_day >= 35
        or exists (select 1 from member_login_challenges where shop_id = p_shop_id and email = v_email and ip_hash = p_ip_hash and created_at > now() - interval '1 day');
    end if;
  else
    -- IP が分からない（Node でヘッダー未設定、中継元が申告しない）: アドレスだけで数える
    v_limited := (select count(*) from member_login_challenges where shop_id = p_shop_id and email = v_email and created_at > now() - interval '15 minutes') >= 5
              or v_dest_day >= 30;
  end if;
  -- ショップ全体: 1 時間・1 日の上限（送信元の評判と Resend の枠を守る）
  v_limited := v_limited
    or (select count(*) from member_login_challenges where shop_id = p_shop_id and created_at > now() - interval '1 hour')
       >= banto_shop_limit(p_shop_id, 'members_login_limits', 'per_hour', 100)
    or (select count(*) from member_login_challenges where shop_id = p_shop_id and created_at > now() - interval '1 day')
       >= banto_shop_limit(p_shop_id, 'members_login_limits', 'per_day', 500);
  if v_limited then
    return jsonb_build_object('send', false, 'challenge_id', gen_random_uuid(), 'mail_from', v_from);
  end if;

  -- 直近 3 つまで有効（新しいコードを出しても、届いたばかりの前のコードが無効にならない）。それより古いものは無効にする
  update member_login_challenges set consumed_at = now()
   where shop_id = p_shop_id and email = v_email and consumed_at is null
     and id not in (select id from member_login_challenges where shop_id = p_shop_id and email = v_email and consumed_at is null order by created_at desc limit 2);
  insert into member_login_challenges (shop_id, email, code_hash, link_hash, ip_hash, return_to, expires_at)
  values (p_shop_id, v_email, p_code_hash, p_link_hash, p_ip_hash, nullif(left(p_return_to, 500), ''),
          now() + make_interval(secs => greatest(60, least(coalesce(p_ttl_seconds, 900), 3600))))
  returning id into v_id;
  -- 0195: このアドレスの会員がもういるか（メールの文を「会員登録」と「ログイン」で分けるだけ。画面・API の応答には出さない）
  v_known := exists (select 1 from customers where shop_id = p_shop_id and lower(email) = v_email);
  return jsonb_build_object('send', true, 'challenge_id', v_id, 'mail_from', v_from, 'known', v_known);
end;
$$;

revoke execute on function member_login_start(uuid, text, text, text, text, text, integer) from public, anon, authenticated;
grant execute on function member_login_start(uuid, text, text, text, text, text, integer) to service_role;

insert into banto_migrations (version) values ('0195_member_login_known');

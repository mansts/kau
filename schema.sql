-- ==========================================
-- Kazakhstan Independence Day
-- Database schema
-- ==========================================

-- 1. Игровые комнаты

CREATE TABLE public.rooms (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    pin TEXT UNIQUE NOT NULL,
    host_id UUID NOT NULL DEFAULT auth.uid(),
    mode TEXT NOT NULL DEFAULT 'kahoot'
        CHECK (mode IN ('kahoot', 'quiz')),
    status TEXT NOT NULL DEFAULT 'waiting'
        CHECK (status IN (
            'waiting', 'question', 'results', 'finished'
        )),
    language TEXT DEFAULT 'ru'
        CHECK (language IN ('ru', 'kk')),
    current_question INTEGER DEFAULT 0,
    question_started_at TIMESTAMPTZ,
    question_duration INTEGER DEFAULT 30,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- 2. Участники

CREATE TABLE public.players (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    room_id UUID NOT NULL
        REFERENCES public.rooms(id) ON DELETE CASCADE,
    user_id UUID NOT NULL DEFAULT auth.uid(),
    nickname TEXT NOT NULL
        CHECK (char_length(nickname) BETWEEN 1 AND 30),
    avatar INTEGER NOT NULL DEFAULT 1
        CHECK (avatar BETWEEN 1 AND 24),
    kahoot_score INTEGER DEFAULT 0,
    quiz_score INTEGER DEFAULT 0,
    total_score INTEGER GENERATED ALWAYS AS
        (kahoot_score + quiz_score) STORED,
    joined_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (room_id, user_id)
);

-- 3. Вопросы

CREATE TABLE public.questions (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    mode TEXT NOT NULL
        CHECK (mode IN ('kahoot', 'quiz')),
    position INTEGER NOT NULL,
    type TEXT NOT NULL DEFAULT 'choice'
        CHECK (type IN (
            'choice', 'boolean', 'text', 'order', 'image'
        )),
    question_ru TEXT NOT NULL,
    question_kk TEXT NOT NULL,
    options_ru JSONB,
    options_kk JSONB,
    image_url TEXT,
    UNIQUE (mode, position)
);

-- 4. Правильные ответы
-- Отдельная закрытая таблица

CREATE TABLE public.answer_keys (
    question_id BIGINT PRIMARY KEY
        REFERENCES public.questions(id) ON DELETE CASCADE,
    correct_answer JSONB NOT NULL
);

-- 5. Ответы участников

CREATE TABLE public.answers (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    room_id UUID NOT NULL
        REFERENCES public.rooms(id) ON DELETE CASCADE,
    player_id UUID NOT NULL
        REFERENCES public.players(id) ON DELETE CASCADE,
    question_id BIGINT NOT NULL
        REFERENCES public.questions(id) ON DELETE CASCADE,
    answer JSONB NOT NULL,
    is_correct BOOLEAN NOT NULL,
    response_time NUMERIC NOT NULL,
    points INTEGER NOT NULL DEFAULT 0,
    submitted_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (player_id, question_id)
);

-- 6. Индексы

CREATE INDEX players_room_idx
    ON public.players(room_id);

CREATE INDEX answers_room_idx
    ON public.answers(room_id);

CREATE INDEX players_score_idx
    ON public.players(room_id, total_score DESC);

-- 7. Безопасность

ALTER TABLE public.rooms ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.players ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.questions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.answer_keys ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.answers ENABLE ROW LEVEL SECURITY;

CREATE POLICY rooms_read
ON public.rooms FOR SELECT
TO authenticated
USING (true);

CREATE POLICY rooms_create
ON public.rooms FOR INSERT
TO authenticated
WITH CHECK (host_id = auth.uid());

CREATE POLICY rooms_update
ON public.rooms FOR UPDATE
TO authenticated
USING (host_id = auth.uid())
WITH CHECK (host_id = auth.uid());

CREATE POLICY rooms_delete
ON public.rooms FOR DELETE
TO authenticated
USING (host_id = auth.uid());

CREATE POLICY players_read
ON public.players FOR SELECT
TO authenticated
USING (true);

CREATE POLICY questions_read
ON public.questions FOR SELECT
TO authenticated
USING (true);

CREATE POLICY answers_read
ON public.answers FOR SELECT
TO authenticated
USING (
    EXISTS (
        SELECT 1 FROM public.players p
        WHERE p.id = player_id
        AND p.user_id = auth.uid()
    )
    OR EXISTS (
        SELECT 1 FROM public.rooms r
        WHERE r.id = room_id
        AND r.host_id = auth.uid()
    )
);

-- 8. Создание комнаты

CREATE OR REPLACE FUNCTION public.create_room(
    p_language TEXT DEFAULT 'ru'
)
RETURNS public.rooms
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_pin TEXT;
    v_room public.rooms;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    LOOP
        v_pin := (
            floor(random() * 900000) + 100000
        )::INTEGER::TEXT;

        BEGIN
            INSERT INTO public.rooms (
                pin, host_id, language
            )
            VALUES (
                v_pin, auth.uid(), p_language
            )
            RETURNING * INTO v_room;

            RETURN v_room;

        EXCEPTION WHEN unique_violation THEN
            -- Генерируем новый PIN
        END;
    END LOOP;
END;
$$;

-- 9. Подключение участника

CREATE OR REPLACE FUNCTION public.join_room(
    p_pin TEXT,
    p_nickname TEXT,
    p_avatar INTEGER
)
RETURNS public.players
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_room public.rooms;
    v_player public.players;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    SELECT * INTO v_room
    FROM public.rooms
    WHERE pin = p_pin
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    -- Восстановление подключения

    SELECT * INTO v_player
    FROM public.players
    WHERE room_id = v_room.id
      AND user_id = auth.uid();

    IF FOUND THEN
        RETURN v_player;
    END IF;

    IF v_room.status <> 'waiting' THEN
        RAISE EXCEPTION 'Game already started';
    END IF;

    IF (
        SELECT count(*) FROM public.players
        WHERE room_id = v_room.id
    ) >= 100 THEN
        RAISE EXCEPTION 'Room is full';
    END IF;

    INSERT INTO public.players (
        room_id, user_id, nickname, avatar
    )
    VALUES (
        v_room.id,
        auth.uid(),
        trim(p_nickname),
        p_avatar
    )
    RETURNING * INTO v_player;

    RETURN v_player;
END;
$$;

-- 10. Запуск вопроса ведущим

CREATE OR REPLACE FUNCTION public.start_question(
    p_room_id UUID,
    p_position INTEGER
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE public.rooms
    SET
        current_question = p_position,
        status = 'question',
        question_started_at = clock_timestamp()
    WHERE id = p_room_id
      AND host_id = auth.uid()
      AND status IN ('waiting', 'results')
      AND EXISTS (
          SELECT 1 FROM public.questions q
          WHERE q.mode = rooms.mode
            AND q.position = p_position
      );

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Cannot start question';
    END IF;
END;
$$;

-- 11. Проверка ответа и начисление баллов

CREATE OR REPLACE FUNCTION public.submit_answer(
    p_room_id UUID,
    p_question_id BIGINT,
    p_answer JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_room public.rooms;
    v_player public.players;
    v_question public.questions;
    v_correct JSONB;
    v_is_correct BOOLEAN;
    v_elapsed NUMERIC;
    v_points INTEGER := 0;
BEGIN
    SELECT * INTO v_room
    FROM public.rooms
    WHERE id = p_room_id
    FOR SHARE;

    IF NOT FOUND OR v_room.status <> 'question' THEN
        RAISE EXCEPTION 'Question is closed';
    END IF;

    SELECT * INTO v_player
    FROM public.players
    WHERE room_id = p_room_id
      AND user_id = auth.uid()
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Player not found';
    END IF;

    SELECT * INTO v_question
    FROM public.questions
    WHERE id = p_question_id
      AND mode = v_room.mode
      AND position = v_room.current_question;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invalid question';
    END IF;

    v_elapsed := EXTRACT(
        EPOCH FROM (
            clock_timestamp() -
            v_room.question_started_at
        )
    );

    IF v_elapsed > v_room.question_duration THEN
        RAISE EXCEPTION 'Time expired';
    END IF;

    SELECT correct_answer INTO v_correct
    FROM public.answer_keys
    WHERE question_id = p_question_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Answer key missing';
    END IF;

    IF v_question.type = 'text' THEN
        v_is_correct := EXISTS (
            SELECT 1
            FROM jsonb_array_elements_text(
                CASE
                    WHEN jsonb_typeof(v_correct) = 'array'
                    THEN v_correct
                    ELSE jsonb_build_array(v_correct)
                END
            ) AS accepted(value)
            WHERE lower(trim(accepted.value)) =
                  lower(trim(p_answer #>> '{}'))
        );
    ELSE
        v_is_correct := p_answer = v_correct;
    END IF;

    IF v_is_correct THEN
        IF v_room.mode = 'kahoot' THEN
            v_points := greatest(
                500,
                least(
                    1000,
                    round(
                        1000 - 500 *
                        v_elapsed /
                        v_room.question_duration
                    )::INTEGER
                )
            );
        ELSE
            v_points := 1000;
        END IF;
    END IF;

    INSERT INTO public.answers (
        room_id,
        player_id,
        question_id,
        answer,
        is_correct,
        response_time,
        points
    )
    VALUES (
        p_room_id,
        v_player.id,
        p_question_id,
        p_answer,
        v_is_correct,
        v_elapsed,
        v_points
    );

    UPDATE public.players
    SET
        kahoot_score = kahoot_score +
            CASE WHEN v_room.mode = 'kahoot'
                THEN v_points ELSE 0 END,
        quiz_score = quiz_score +
            CASE WHEN v_room.mode = 'quiz'
                THEN v_points ELSE 0 END
    WHERE id = v_player.id;

    RETURN jsonb_build_object(
        'accepted', true
    );
END;
$$;

-- 12. Завершение вопроса

CREATE OR REPLACE FUNCTION public.finish_question(
    p_room_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE public.rooms
    SET status = 'results'
    WHERE id = p_room_id
      AND host_id = auth.uid()
      AND status = 'question';
END;
$$;

-- 13. Переход к Quiz

CREATE OR REPLACE FUNCTION public.switch_to_quiz(
    p_room_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE public.rooms
    SET
        mode = 'quiz',
        status = 'waiting',
        current_question = 0,
        question_started_at = NULL
    WHERE id = p_room_id
      AND host_id = auth.uid()
      AND mode = 'kahoot'
      AND status IN ('results', 'finished');
END;
$$;

-- 14. Завершение игры

CREATE OR REPLACE FUNCTION public.finish_game(
    p_room_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE public.rooms
    SET status = 'finished'
    WHERE id = p_room_id
      AND host_id = auth.uid();
END;
$$;

-- 15. Ограничение доступа

REVOKE ALL ON public.answer_keys
FROM anon, authenticated;

REVOKE INSERT, UPDATE, DELETE
ON public.players, public.answers, public.questions
FROM anon, authenticated;

GRANT SELECT
ON public.rooms, public.players,
   public.questions, public.answers
TO authenticated;

REVOKE EXECUTE ON FUNCTION
    public.create_room(TEXT),
    public.join_room(TEXT, TEXT, INTEGER),
    public.start_question(UUID, INTEGER),
    public.submit_answer(UUID, BIGINT, JSONB),
    public.finish_question(UUID),
    public.switch_to_quiz(UUID),
    public.finish_game(UUID)
FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION
    public.create_room(TEXT),
    public.join_room(TEXT, TEXT, INTEGER),
    public.start_question(UUID, INTEGER),
    public.submit_answer(UUID, BIGINT, JSONB),
    public.finish_question(UUID),
    public.switch_to_quiz(UUID),
    public.finish_game(UUID)
TO authenticated;

-- 16. Realtime

ALTER PUBLICATION supabase_realtime
ADD TABLE public.rooms;

ALTER PUBLICATION supabase_realtime
ADD TABLE public.players;

ALTER PUBLICATION supabase_realtime
ADD TABLE public.answers;
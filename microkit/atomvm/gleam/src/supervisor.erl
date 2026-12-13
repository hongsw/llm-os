-module(supervisor).
-export([start/0]).

start() ->
    S = self(),
    {C1, R1} = spawn_opt(fun() -> child(S) end, [monitor]),
    C1 ! {request, <<"req-1">>},
    {Q1, A1} = receive {reply, Q1a, C1, A1a} -> {Q1a, A1a} end,
    C1 ! crash,
    Down = receive {'DOWN', R1, process, C1, Why} -> {C1, Why} end,
    {C2, _R2} = spawn_opt(fun() -> child(S) end, [monitor]),
    C2 ! {request, <<"req-2">>},
    {Q2, A2} = receive {reply, Q2a, C2, A2a} -> {Q2a, A2a} end,
    {S, C1, C2, Q1, A1, Down, Q2, A2}.

child(S) ->
    receive
        {request, Q} -> S ! {reply, Q, self(), service:respond(Q)}, child(S);
        crash -> exit(intentional)
    end.

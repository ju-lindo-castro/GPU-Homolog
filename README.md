# GPU Homolog

Protocolo automatizado de homologação, diagnóstico e benchmark para servidores de IA com múltiplas GPUs NVIDIA. Referência: Dell PowerEdge XE7745 com 8× NVIDIA RTX PRO 6000 Blackwell. Também funciona com outros modelos, como Supermicro AS-4125GS-TNRT com 8× NVIDIA L40S.

A bateria de testes verifica:

- **Saúde do hardware:** GPUs presentes, link PCIe, diagnóstico oficial NVIDIA DCGM.
- **Estabilidade térmica e elétrica (burn-in):** temperatura, throttling, ECC e eventos Xid sob carga.
- **Comunicação entre GPUs:** banda e integridade de dados com NCCL AllReduce.
- **Desempenho real de inferência:** Llama 3.3 70B no vLLM com Tensor Parallelism 8.

Ao final, o orquestrador gera um relatório **APROVADO / REPROVADO** com os motivos e um pacote com todas as evidências.

---

## Pré-requisitos

1. Ubuntu 24.04 (recomendado), x86_64.
2. Acesso root ou sudo.
3. Driver NVIDIA: **se não estiver instalado, o Módulo 1 instala automaticamente** o driver com open kernel modules (`nvidia-open`, do repositório oficial da NVIDIA) e **reinicia o servidor**, com aviso de 60 segundos (Ctrl+C cancela). Um driver já instalado precisa suportar **CUDA 12.8 ou superior**, a exigência da arquitetura Blackwell.
4. Token do Hugging Face com permissão *Read*, em uma conta que tenha aceitado a licença do modelo `meta-llama/Llama-3.3-70B-Instruct`.
5. Acesso à internet: repositórios apt (Ubuntu, NVIDIA CUDA, NVIDIA Container Toolkit), GitHub, Docker Hub e Hugging Face.

Todo o restante (driver NVIDIA, Fabric Manager, CUDA Toolkit, NCCL, DCGM 4, Docker, NVIDIA Container Toolkit, jq, dmidecode etc.) é instalado automaticamente pelo Módulo 1. Antes e depois de cada instalação, as dependências de execução de cada componente são verificadas e, quando possível, corrigidas automaticamente (veja [Verificação de dependências](#verificação-de-dependências)).

> **Use somente em servidor dedicado ao teste.** O GPU-Homolog altera o sistema: instala e remove pacotes, desativa as atualizações automáticas do Ubuntu, trava o kernel, instala e reinicia serviços e pode reiniciar o servidor. Ele foi feito para servidores ainda não liberados ou devolvidos para avaliação, reinstalados com Ubuntu limpo antes e depois da homologação. Como proteção, o Módulo 1 não executa se houver processos usando as GPUs ou containers rodando. Para ignorar essa trava, execute como root com `HOMOLOG_IGNORAR_TRAVA=1`.

---

## Início rápido (copiar e colar)

> O repositório precisa estar **público** para o download funcionar sem autenticação.
> A bateria completa leva várias horas: abra uma sessão `tmux` antes, para que a execução continue mesmo se a conexão SSH cair. Sem o tmux, a queda da conexão encerra a homologação (o orquestrador para a telemetria antes de sair).

**1. Abra uma sessão tmux:**

```bash
tmux new -s homologacao
```

**2. Baixe, extraia e execute (troque `<HF_TOKEN>` pelo token do Hugging Face):**

```bash
mkdir -p ~/GPU-Homolog && curl -fsSL https://github.com/ju-lindo-castro/GPU-Homolog/archive/refs/heads/main.tar.gz | tar -xz -C ~/GPU-Homolog --strip-components=1 && cd ~/GPU-Homolog && chmod +x *.sh && ./00_homologacao.sh -t <HF_TOKEN>
```

Os scripts ficam em `~/GPU-Homolog`; rodar o comando de novo atualiza os scripts para a versão mais recente do repositório. Os resultados ficam em `~/homologacao/relatorios/`.

> **Servidor sem driver NVIDIA:** a primeira execução instala o driver e **reinicia o servidor automaticamente**, com aviso de 60 segundos (Ctrl+C cancela). Depois do reboot, abra a sessão tmux e execute o **mesmo comando** de novo para rodar a homologação.

**Para voltar à sessão depois de desconectar:**

```bash
tmux attach -t homologacao
```

<details>
<summary>Alternativas: pacote .zip ou execução direta sem baixar o pacote</summary>

**Com o pacote .zip** (instala o `unzip`, se necessário):

```bash
sudo apt-get install -y unzip && cd ~ && wget -q https://github.com/ju-lindo-castro/GPU-Homolog/archive/refs/heads/main.zip -O GPU-Homolog.zip && rm -rf /tmp/gpu-homolog-zip ~/GPU-Homolog && unzip -q -o GPU-Homolog.zip -d /tmp/gpu-homolog-zip && mv /tmp/gpu-homolog-zip/*/ ~/GPU-Homolog && rm -rf /tmp/gpu-homolog-zip GPU-Homolog.zip && cd ~/GPU-Homolog && chmod +x *.sh && ./00_homologacao.sh -t <HF_TOKEN>
```

**Direto do GitHub, sem baixar o pacote** (o orquestrador baixa os demais módulos para `~/homologacao/scripts`):

```bash
curl -fsSL https://raw.githubusercontent.com/ju-lindo-castro/GPU-Homolog/main/00_homologacao.sh | sudo bash -s -- -t <HF_TOKEN>
```

**Uma versão específica** (branch ou tag), em vez da `main`: troque `main` pelo nome da versão nas URLs acima. No modo direto, use também `-b <versao>` no final do comando.

**Servidor com quantidade de GPUs diferente de 8:** acrescente `-n <quantidade>` (ex.: `-n 4`). O valor é repassado a todos os módulos: auditoria de hardware, DCGM, NCCL (`-g`) e vLLM (tensor parallel).

**Sem o token na linha de comando** (com `-t`, ele fica visível no `ps` enquanto a homologação roda): passe o token pela variável `HF_TOKEN`, por exemplo `sudo HF_TOKEN=<token> ./00_homologacao.sh`. O orquestrador também envia o token ao Hugging Face e ao container do vLLM por arquivo temporário, fora da linha de comando.

</details>

---

## Scripts

| Arquivo | Módulo | Função |
|---|---|---|
| `00_homologacao.sh` | 0 · Orquestrador | Executa todos os módulos em sequência, analisa a telemetria e gera o relatório final |
| `01_inventario.sh` | 1 · Inventário | Instala dependências, coleta o inventário e audita GPUs, PCIe e containers |
| `02_dcgm_diag_completo.sh` | 2 · DCGM | Diagnóstico oficial NVIDIA (níveis 1 a 4), com avaliação de FAIL/WARN |
| `03_nccl_test.sh` | 3 · NCCL | Banda e integridade da comunicação entre GPUs, com e sem P2P |
| `04_telemetria.sh` | 4 · Telemetria | Coleta em background de temperatura, energia, clocks, PCIe, ECC e log do kernel |
| `05_vllm_benchmark.sh` | 5 · vLLM | Benchmark de inferência com Llama 3.3 70B (tensor parallel = quantidade de GPUs, até 8) |
| `lib_dependencias.sh` | Biblioteca | Verificação de dependências e detecção do perfil da GPU, usada por todos os módulos (não é executada diretamente) |
| `perfis_gpu.conf` | Perfis | Requisitos de cada modelo de GPU (veja [Perfis de GPU](#perfis-de-gpu)) |

Os arquivos devem ficar no mesmo diretório: todos os módulos carregam a `lib_dependencias.sh` (que lê o `perfis_gpu.conf`) e não executam sem ela. Se o orquestrador for executado sozinho, ele baixa os módulos 01 a 05, a biblioteca e os perfis do GitHub automaticamente.

---

## Fluxo de execução

### Opção 1 — Automatizada (recomendada)

Use o comando do [Início rápido](#início-rápido-copiar-e-colar). Com os scripts já baixados, basta:

```bash
cd ~/GPU-Homolog && ./00_homologacao.sh -t <HF_TOKEN>
```

O orquestrador roda como root do começo ao fim. Uma falha de teste não interrompe a bateria: em um host com problema relatado pelo cliente, todas as evidências são importantes. A sequência é:

1. Inventário e auditoria de hardware (Módulo 1)
2. Início da telemetria (Módulo 4)
3. DCGM triagem, níveis 1 e 2 (Módulo 2): leva poucos minutos e aponta uma GPU já defeituosa antes dos testes de carga
4. Teste NCCL (Módulo 3)
5. Benchmark vLLM (Módulo 5)
6. DCGM estresse, níveis 3 e 4 (Módulo 2): os níveis longos, que mais costumam derrubar GPUs instáveis
7. Fim da telemetria e análise do burn-in. Se a telemetria não tiver iniciado, o burn-in não é avaliado, mas o log do kernel (Xid, GPU caída do barramento) é analisado assim mesmo

NCCL e vLLM rodam antes do estresse longo para que a banda e o throughput sejam medidos com as GPUs saudáveis. Depois do NCCL e do vLLM, o orquestrador verifica a saúde das GPUs com `02_dcgm_diag_completo.sh --health`.

Arquivos gerados em `~/homologacao/relatorios/`:

| Arquivo | Conteúdo |
|---|---|
| `relatorio_<host>_<data>.txt` | Resultado (APROVADO, REPROVADO, INCONCLUSIVO, PENDENTE - REBOOT NECESSÁRIO ou NÃO EXECUTADO) e motivos, status e duração de cada etapa, linha do tempo dos eventos, eventos do BMC, resumo de cada teste, tabela térmica por GPU, versões de software, fabricante, modelo, serial e BIOS do servidor |
| `homologacao_<host>_<data>.tar.gz` | Todos os arquivos gerados na execução (sem o dataset e sem o código do nccl-tests) |
| `00_orquestrador_<host>_<data>.log` | Saída completa de todos os módulos |
| `baseline_<perfil>_<host>_<data>.csv` | Uma linha com perfil, versões, resultado, banda do NCCL (sem P2P e com P2P/NVLink) e throughput do vLLM, para montar a referência de desempenho de cada modelo |

Se o Módulo 1 instalar o driver, o orquestrador grava um relatório **PENDENTE - REBOOT NECESSÁRIO**, avisa e reinicia o servidor. Se o driver estiver ausente e a instalação falhar, ou se o driver não responder, o resultado é **NÃO EXECUTADO** com a causa real: os demais testes não rodam, para não gerar reprovações enganosas.

O orquestrador também encerra como **NÃO EXECUTADO** quando o servidor está em uso (trava de segurança) ou quando o Fabric Manager não concluiu o treinamento do NVLink.

Logo no início, ele confirma se o token do Hugging Face tem acesso ao modelo do vLLM. Etapas que não podem rodar por configuração do ambiente (token sem acesso, CUDA/NCCL ou Docker não instalados, plataforma não pronta no DCGM) ficam como **NÃO EXECUTADO** com a causa e não reprovam o hardware. Se nada reprovar, mas alguma etapa tiver ficado sem rodar por esse motivo, o resultado é **INCONCLUSIVO** (código `1`): corrija a configuração e repita.

Antes do NCCL e do vLLM, o orquestrador executa o módulo correspondente com `--dependencias` (verifica e corrige o que puder) e consulta o registro `inventario/dependencias.txt`. Uma dependência faltando deixa a etapa como **NÃO EXECUTADO** com a causa, e o resultado como INCONCLUSIVO; uma falha de dependência durante a etapa (por exemplo, na compilação do `nccl-tests`) também. O relatório tem uma seção **DEPENDÊNCIAS** com a contagem por status e os itens corrigidos, com aviso ou faltando.

Em servidores com **NVSwitch** (H100 SXM5, H200 SXM e B300), a rodada do NCCL **com P2P** passa pelo NVLink e é a rodada oficial do NVLink. Se ela travar, falhar, terminar incompleta ou corromper dados, o resultado é **INCONCLUSIVO** (não REPROVADO), com a indicação de que a falha foi no uso do NVLink. A rodada sem P2P continua sendo o critério de aprovação do NCCL.

O relatório também traz os **eventos críticos do BMC (SEL)**, separando os registrados durante o teste (que entram como avisos) do histórico anterior. Os eventos novos são identificados pelo número do registro, porque o relógio do BMC pode estar errado.

Se uma GPU travar ou cair do barramento em qualquer etapa, essa etapa é a **falha primária**: o relatório identifica a GPU (índice, PCI e serial) e as etapas seguintes ficam como **NÃO EXECUTADO**, porque rodariam sobre hardware quebrado. A telemetria é sempre encerrada e analisada, para preservar as evidências. Faltas de resposta do `nvidia-smi` depois da falha aparecem como consequência; as anteriores, como sinal precoce.

A **linha do tempo** do relatório mostra o início e o fim de cada etapa e associa cada Xid e cada falta de resposta do `nvidia-smi` à etapa (e ao nível do DCGM) em que ocorreu, com a GPU correspondente. Por exemplo:

```
2026-11-25 22:19:22  Xid 119 na GPU 1 (PCI 0000:21:00, serial 1324023086915) (3x) - etapa 6, DCGM estresse (niveis 3 a 4), nivel 3
```

Como o log do kernel é lido desde o boot, Xids anteriores aos testes aparecem como "antes do inicio da homologacao".

### Opção 2 — Manual (módulo a módulo)

1. `./01_inventario.sh`: prossiga somente se o log terminar com `STATUS DO HARDWARE: SAUDAVEL` e sem nenhum `ALERTA CRITICO`.
2. `./04_telemetria.sh start`
3. `./02_dcgm_diag_completo.sh 2`: triagem (níveis 1 e 2). Prossiga somente com código de saída `0`.
4. `./03_nccl_test.sh`: prossiga somente com código de saída `0`.
5. `export HF_TOKEN=<seu_token>` e, em seguida, `./05_vllm_benchmark.sh`
6. `./02_dcgm_diag_completo.sh 3 4`: estresse (níveis 3 e 4; pode levar horas).
7. `./04_telemetria.sh stop`

Para conferir o código de saída de um módulo, execute `echo $?` logo após o término. Entre as etapas, `./02_dcgm_diag_completo.sh --health` confirma se as GPUs continuam saudáveis (código `0`) ou se alguma travou (código `2`).

---

## Critérios de reprovação

O servidor é **REPROVADO** se ocorrer qualquer um dos itens abaixo.

| Origem | Critério |
|---|---|
| Inventário | Menos de 8 GPUs no PCIe ou no driver; GPU com link PCIe abaixo da geração máxima suportada pela própria GPU (ex.: L40S = Gen4, RTX PRO 6000 Blackwell = Gen5) ou com largura menor que x16; GPU pendente de reboot (*Recovery Action*) |
| DCGM | Qualquer teste com `FAIL`; qualquer `WARN` maligno (ECC, Xid, throttling, PCIe, energia, desempenho abaixo do limite ou aviso não catalogado); GPU caiu do barramento ou travou (pendente de reset) |
| NCCL | Corrupção de dados (`#wrong` ≠ 0 ou `Out of bounds values` ≠ 0) na rodada sem P2P, ou na rodada com P2P em servidores sem NVSwitch; teste incompleto; banda abaixo de `MIN_BUSBW_GBPS` (se definido); GPU em falha na verificação de saúde ao fim da etapa |
| vLLM | Falha na execução do benchmark (exceto por dependência faltando); GPU em falha na verificação de saúde ao fim da etapa |
| Telemetria | GPU acima de **90 °C**; throttling térmico, HW Slowdown ou Power Brake; GPU que não atinge, sob carga, a geração PCIe máxima que ela suporta; erros ECC não corrigidos; `nvidia-smi` sem resposta |
| Kernel | Xid crítico (48, 61, 62, 63, 64, 74, 79, 92, 94, 95, 119, 120, 154) ou *GPU has fallen off the bus* |

Problemas de configuração do ambiente (dependência faltando, container Docker sem acesso às GPUs, CUDA ou driver abaixo do mínimo do perfil, MIG habilitado, pacotes não instalados, espaço em disco insuficiente, token sem acesso ao modelo, Fabric Manager sem concluir) **não reprovam**: a etapa afetada fica como NÃO EXECUTADO e o resultado, INCONCLUSIVO.

Problemas de **NVLink** em servidores com NVSwitch também deixam o resultado **INCONCLUSIVO**, com a causa: falha na rodada do NCCL com NVLink, quantidade de links NVLink ativos diferente entre as GPUs, GPU sem nenhum link ativo ou NVSwitch não detectado quando o perfil exige. Um servidor com modelos de GPU diferentes fica como **NÃO EXECUTADO**.

Ficam **apenas registrados**, sem reprovar: o throughput do vLLM, a banda do NCCL (enquanto `MIN_BUSBW_GBPS=0`), a indisponibilidade de P2P, os avisos benignos do DCGM (Persistence Mode, recurso não suportado, modo MIG) e os Xids não críticos.

> O log do kernel é lido desde o boot, então inclui eventos anteriores aos testes. Isso é útil para investigar reclamações do cliente; a linha do tempo do relatório indica quais eventos aconteceram antes do início da homologação.

---

## Verificação de dependências

Para cada software instalado pela homologação, a `lib_dependencias.sh` verifica em três fases:

1. **Pré-requisitos antes de instalar:** sistema de pacotes íntegro, espaço em disco, acesso aos repositórios, headers do kernel em uso, compilador e DKMS.
2. **Instalação:** feita pelo próprio módulo, como antes.
3. **Dependências de execução e teste funcional mínimo:** bibliotecas encontradas, serviços ativos, módulos do kernel carregados e uma operação real (listar as GPUs, compilar e executar um kernel CUDA, listar os adaptadores no `ibstat`, ver o fabric concluído).

Cada verificação vira uma linha em `~/homologacao/inventario/dependencias.txt`, no formato `componente | dependência | esperado | encontrado | status`:

| Status | Significado |
|---|---|
| `OK` | Presente |
| `CORRIGIDO` | Faltava e foi instalado ou carregado automaticamente (módulos do kernel carregados também ficam em `/etc/modules-load.d/gpu-homolog.conf`) |
| `FALTANDO` | Não foi possível resolver: a etapa que depende dela fica NÃO EXECUTADO e o resultado, INCONCLUSIVO |
| `AVISO` | Não bloqueia (acesso à rede, teste funcional, recurso opcional); registrado para diagnóstico |

| Componente | O que é verificado |
|---|---|
| Sistema base | `dpkg` sem pacotes com erro; espaço livre na raiz (aviso abaixo de 25 GB); ferramentas (wget, curl, lspci, ipmitool, dmidecode, gpg); acesso aos repositórios NVIDIA, GitHub, Docker Hub e Hugging Face (só aviso: um proxy pode bloquear o teste e liberar o uso real) |
| BMC/IPMI | Módulos `ipmi_devintf` e `ipmi_si` carregados e `ipmitool sel info` respondendo; sem eles, os eventos do BMC somem do relatório |
| Driver NVIDIA | Antes de instalar: headers do kernel em uso, gcc, make, DKMS, Secure Boot e `nouveau`. Depois: módulo `nvidia` carregado e `nvidia-smi` respondendo |
| Fabric Manager (só NVSwitch) | No Blackwell: `rdma-core`, `ibstat` (`infiniband-diags`), módulos `ib_umad` e `mlx5_ib`, verificados **antes** de instalar ou reiniciar o serviço, e NVLSM. Versão igual à do driver, serviço ativo e fabric `Completed`. NSCQ (Hopper) e NVSDM (Blackwell) para o DCGM monitorar os NVSwitches |
| CUDA Toolkit | `g++`; CUDA do driver ≥ 12.8; compilação de um kernel mínimo para a arquitetura das GPUs (falha = FALTANDO) e execução em todas as GPUs (falha = só aviso, porque pode ser defeito de hardware, avaliado pelo DCGM) |
| NCCL e nccl-tests | `libnccl2` e `libnccl-dev` na mesma versão e visíveis no `ldconfig`; git, make, `g++`; cópia local ou acesso ao GitHub; compilação e bibliotecas do `all_reduce_perf` (`ldd`) |
| DCGM | `libnuma1`, `jq`, `dcgmi` (o `numactl` é opcional); serviço `nvidia-dcgm`; GPUs e, em HGX, NVSwitches no `dcgmi discovery` |
| Docker | `docker` e `nvidia-ctk`; serviço ativo; runtime `nvidia` registrado; GPUs visíveis no container |
| vLLM | Espaço livre no cache do Hugging Face (`VLLM_MIN_HF_GB`, descontando o que do modelo já estiver baixado) e no Docker (`VLLM_MIN_DOCKER_GB`, se a imagem não estiver presente); acesso ao Docker Hub e ao Hugging Face; acesso do token ao modelo; dataset |
| Telemetria | `setsid`, `nohup`, `timeout` e leitura do `dmesg` |

Os Módulos 3 e 5 aceitam `--dependencias`, que só verifica (e corrige o que puder) e sai com `0` se tudo estiver pronto:

```bash
./03_nccl_test.sh --dependencias
./05_vllm_benchmark.sh --dependencias
```

---

## Perfis de GPU

O `perfis_gpu.conf` descreve os requisitos de cada modelo. O perfil é identificado em duas etapas:

1. **Antes do driver:** pelo ID PCI das GPUs no `lspci` (num Ubuntu limpo ainda não há `nvidia-smi`).
2. **Depois do driver:** pelo nome informado pelo `nvidia-smi`, que tem prioridade.

O hardware detectado sempre vale mais que o perfil: divergências (ID PCI não cadastrado, NVSwitch presente sem estar no perfil, geração PCIe diferente) viram `AVISO DE PERFIL` no relatório, não correção silenciosa. GPU sem perfil segue o comportamento genérico; servidor com modelos diferentes fica NÃO EXECUTADO. O perfil detectado fica em `inventario/perfil_gpu.txt` e aparece no cabeçalho do relatório.

| Perfil | ID PCI | CC | CUDA mín. | Driver mín. | NVSwitch / FM | NVLink | PCIe | Memória | Potência | MIG |
|---|---|---|---|---|---|---|---|---|---|---|
| `a100-80gb-pcie` | `20b5` | 8.0 | 12.8 | 570.26 | não | ponte opcional | Gen4 | 80 GB | 300 W | sim |
| `h100-pcie` | `2331` | 9.0 | 12.8 | 570.26 | não | ponte opcional | Gen5 | 80 GB | 350 W | sim |
| `h100-sxm5` | `2330` | 9.0 | 12.8 | 570.26 | sim (NSCQ) | via NVSwitch | Gen5 | 80 GB | 700 W | sim |
| `h200-sxm` | `2335` (a confirmar) | 9.0 | 12.8 | 570.26 | sim (NSCQ) | via NVSwitch | Gen5 | 141 GB | 700 W | sim |
| `l40s` | `26b9` | 8.9 | 12.8 | 570.26 | não | não | Gen4 | 48 GB | 350 W | não |
| `rtx-pro-6000-bse` | `2bb5` (a confirmar) | 12.0 | 12.8 | 570.26 | não | não | Gen5 | 96 GB | 600 W | sim |
| `b300-sxm6` | `3182` | 10.3 | 12.9 | 575.51.03 | sim (NVLSM, NVSDM, ferramentas IB) | via NVSwitch | Gen6 | 288 GB | 1100 W | ? |

O que o perfil muda:

- **Driver:** se o driver instalado estiver abaixo do mínimo do perfil, o Módulo 1 atualiza o `nvidia-open` pelo repositório NVIDIA e reinicia (uma tentativa). Se não conseguir, gera `ALERTA CRITICO DE SOFTWARE` (resultado INCONCLUSIVO).
- **CUDA Toolkit:** o mínimo passa a ser o do perfil (B300 exige 12.9, por causa da arquitetura `sm_103`).
- **NVSwitch e NVLink:** em perfil com NVSwitch, o Módulo 1 confere o estado de Fabric e os links NVLink ativos de cada GPU (`inventario/nvlink.txt`); a rodada do NCCL com P2P vira a rodada oficial do NVLink. Em perfil com ponte NVLink opcional, pontes em só parte das GPUs geram aviso.
- **PCIe:** a geração máxima informada pela própria GPU continua sendo a referência; o perfil só gera aviso quando diverge.
- **MIG:** se estiver habilitado, o Módulo 1 desativa; se não conseguir, gera pendência.
- **Potência:** limite atual abaixo do padrão da GPU (power capping) gera `AVISO DE PLATAFORMA`.
- **DCGM:** mensagens catalogadas no campo `dcgm_benignos` do perfil são tratadas como avisos benignos. O campo começa vazio e só deve ser preenchido com base no JSON de uma execução real do modelo.
- **Temperatura:** o critério continua o mesmo para todos os modelos (`MAX_GPU_TEMP_C`, lido de `temperature.gpu`).

IDs marcados como "a confirmar" vieram de fontes secundárias. Na primeira homologação desses modelos, o relatório traz um `AVISO DE PERFIL` confirmando ou corrigindo o ID; atualize o `perfis_gpu.conf` com o `lspci -nn` do servidor.

Fontes dos valores: página oficial [CUDA GPUs](https://developer.nvidia.com/cuda/gpus) (capacidade de computação); notas de versão do CUDA 12.8 e 12.9 (arquiteturas `sm_120` e `sm_103`) e tabela de compatibilidade de drivers do CUDA Toolkit (driver mínimo); [guia de instalação do DCGM](https://docs.nvidia.com/datacenter/dcgm/latest/installation.html) (NSCQ para Hopper, NVSDM para Blackwell); [guia do Fabric Manager](https://docs.nvidia.com/datacenter/tesla/fabric-manager-user-guide/index.html) (NVLSM nas plataformas com NVSwitch de quarta geração); datasheets NVIDIA de cada modelo (NVLink, PCIe, memória, potência, MIG); lista de chips suportados do driver NVIDIA (IDs PCI); e o `lspci`/`nvidia-smi` de servidores homologados (IDs da L40S e da B300, PCIe Gen6 e 1100 W da B300).

Para referências de desempenho (banda do NCCL e throughput do vLLM) não há valor oficial: cada homologação gera `relatorios/baseline_<perfil>_<host>_<data>.csv`. Como os servidores são reinstalados depois do teste, guarde esses arquivos (eles vão no pacote `.tar.gz`) para montar a referência de cada modelo.

---

## Detalhes dos módulos

### Módulo 1 — Inventário e preparação do ambiente

- **Prepara o sistema de pacotes:** desativa as atualizações automáticas do Ubuntu durante o teste (elas travam o apt e instalam kernel novo), espera instalações em andamento e conclui instalações interrompidas. Se a instalação quebrada for de um kernel diferente do que está em uso (caso típico: o DKMS não consegue compilar o módulo NVIDIA para o kernel novo), remove esses pacotes e trava o kernel. Em qualquer outro caso, emite um único `AVISO DE SOFTWARE` com a causa. O registro completo fica em `inventario/pacotes_reparo.log`.
- Identifica o **perfil da GPU** (veja [Perfis de GPU](#perfis-de-gpu)) e aplica os requisitos dele: driver e CUDA mínimos, NVSwitch, links NVLink, MIG desligado e limite de potência.
- Verifica as dependências de cada componente que instala (veja [Verificação de dependências](#verificação-de-dependências)) e começa um registro novo em `inventario/dependencias.txt` a cada execução.
- Se o driver estiver instalado mas o módulo do kernel não carregar, tenta `modprobe nvidia` antes de pedir reboot. Se não carregar, registra a causa (erro do `modprobe`, Secure Boot e `dkms status`) e reinicia **uma vez**; se o módulo continuar sem carregar, o resultado é NÃO EXECUTADO com a causa, sem loop de reboot.
- O driver é sempre o mais recente do repositório NVIDIA (sem branch fixo); o branch instalado aparece no log e no relatório.
- Se o **driver NVIDIA** estiver ausente, instala o `nvidia-open` (com os headers do kernel) e pede reboot, com código de saída `4`. Rodando sozinho, o próprio módulo avisa e reinicia o servidor em 60 segundos. Avisa se o Secure Boot estiver habilitado, porque ele pode impedir o carregamento do módulo do driver.
- **Fabric Manager** (só em servidores com NVSwitch: H100, H200 e B300 SXM): no Blackwell, garante primeiro as dependências do NVLSM (`rdma-core`, `infiniband-diags` com o `ibstat`, módulo `ib_umad`); instala o Fabric Manager na mesma versão do driver (mais NVSDM e NVLSM no Blackwell), ativa o serviço e espera o treinamento do NVLink concluir (até `FM_WAIT_MAX`, 10 minutos). Se o repositório não tiver Fabric Manager para a versão do driver, realinha driver e Fabric Manager pelo repositório NVIDIA e reinicia o servidor (código `4`). Se mesmo assim o fabric não concluir, registra `NAO EXECUTADO` com a causa: sem o fabric, o CUDA não inicializa e os testes dariam falsas reprovações.
- Configura o repositório oficial NVIDIA CUDA e instala o **CUDA Toolkit** e a **NCCL** na versão alinhada ao CUDA suportado pelo driver (mínimo 12.8). Remove o `nvidia-cuda-toolkit` do Ubuntu, que não suporta Blackwell.
- Compila e executa um kernel CUDA mínimo em cada GPU, para validar toolkit, compilador, driver e fabric antes dos testes.
- Instala o **DCGM 4** (`datacenter-gpu-manager-4-cuda<major>`), migrando automaticamente do DCGM 3.x.
- Instala o **Docker** e o **NVIDIA Container Toolkit** (versão fixa `1.20.2-1`) e confirma que um container enxerga as 8 GPUs.
- Coleta o inventário: `nvidia-smi -q`, topologia, PCIe, CPU, memória, discos, `lspci`, IPMI SEL e versões de software.
- Audita a quantidade de GPUs (8 por padrão, ou o valor de `-n`), o link PCIe de cada GPU (geração máxima suportada pela própria GPU, largura x16) e o estado de *Recovery Action*.
- Registra o modo do IOMMU e a linha de comando do kernel. Avisa quando o IOMMU está em modo de tradução, porque isso pode fazer o P2P entre GPUs falhar ou corromper dados (veja [Solução de problemas](#solução-de-problemas)). Em servidores com NVSwitch, o aviso cita o impacto no GPUDirect RDMA, porque nesses servidores o P2P entre GPUs passa pelo NVLink.

### Módulo 2 — Diagnóstico DCGM

```bash
./02_dcgm_diag_completo.sh [NIVEL_MAXIMO]          # níveis 1 até o máximo (padrão: 4)
./02_dcgm_diag_completo.sh <NIVEL_MIN> <NIVEL_MAX>  # intervalo de níveis, ex.: 3 4
./02_dcgm_diag_completo.sh --health                 # só verifica a saúde das GPUs
```

- Executa os níveis pedidos em sequência. Os níveis 3 e 4 geram estresse intenso e podem levar horas. Os níveis do DCGM são cumulativos (o nível 4 inclui os testes do 3): a escada 3 → 4 é intencional, para saber em que nível uma GPU instável cai.
- Cada nível tem um limite de tempo (`DCGM_TIMEOUT_L1` a `DCGM_TIMEOUT_L4`: 20 min, 1 h, 3 h e 6 h). Se estourar, a verificação de saúde decide: GPU em falha = código `2`; GPUs saudáveis (NVVS travado) = `HARDWARE NAO AVALIADO NO NIVEL N` e código `1`, que o orquestrador trata como NÃO EXECUTADO (INCONCLUSIVO).
- Testes pulados pelo DCGM (`Skip` / `Not Run`) são listados no log e no relatório. Um nível sem nenhum teste aprovado e sem falhas também é `HARDWARE NAO AVALIADO` (código `1`), em vez de "concluído com sucesso".
- Antes e depois de cada nível, verifica a saúde das GPUs: contagem no PCIe e no driver, *Recovery Action* e Xid crítico no `dmesg`. Se uma GPU travar, informa qual (índice, PCI e serial) e encerra com código 2. Cada consulta ao `nvidia-smi` nessa verificação tem limite de 60 segundos (`HEALTH_SMI_TIMEOUT`): sem resposta, conta como GPU ou driver travado.
- `--health` faz só essa verificação, sem rodar o DCGM, e sai com `0` (saudável) ou `2` (GPU em falha). O orquestrador a usa entre as etapas; o log fica em `dcgm/health_<data>.log`.
- Lê o JSON de cada nível e lista cada falha ou aviso com o teste, a GPU e a motivação. Avisos benignos são registrados e o teste continua. Para tratar um novo aviso como benigno, adicione o padrão na função `classify_warning`.
- Lê também o motivo registrado no resumo de cada teste (`test_summary`), onde o DCGM 4 costuma colocá-lo. Falhas causadas pelo ambiente (Fabric Manager sem concluir, CUDA sem inicializar) encerram com código `1` e a mensagem `PLATAFORMA NAO PRONTA`, sem reprovar o hardware.
- Eleva-se automaticamente para root.

> Em GPUs que não são de datacenter (GeForce, Quadro e as versões Workstation da linha RTX PRO), o DCGM tem funcionalidade limitada: o diagnóstico fica restrito ao nível 1. A RTX PRO 6000 Blackwell Server Edition é GPU de datacenter e não tem essa restrição. Na primeira execução em um novo modelo, revise o JSON para confirmar quais testes rodaram.

### Módulo 3 — NCCL AllReduce

- Compila o `nccl-tests` para a arquitetura detectada das GPUs (por exemplo, L40S = `sm_89` e RTX PRO 6000 Blackwell = `sm_120`), usando o CUDA e a NCCL do Módulo 1.
- **Rodada 1, com P2P:** timeout de 10 minutos.
  - **Servidor com NVSwitch:** passa pelo NVLink e é a rodada oficial do NVLink. O transporte usado pelo NCCL fica registrado (`NCCL_DEBUG=INFO`, só no arquivo). Se travar, falhar, terminar incompleta ou corromper dados, o resumo traz `NVLINK FALHOU: <motivo>` e o orquestrador marca a etapa como INCONCLUSIVO.
  - **Demais servidores (diagnóstico):** se travar ou falhar, é registrada como "P2P indisponível". Em plataformas com ACS/IOMMU (como o XE7745) o P2P nativo pode ser restrito.
- **Rodada 2, sem P2P (`NCCL_P2P_DISABLE=1`):** é o critério oficial de aprovação.
- Gera `benchmark/nccl_resumo.txt` com a banda das duas rodadas, a integridade dos dados e o commit do `nccl-tests` usado.

### Módulo 4 — Telemetria em background

```bash
./04_telemetria.sh start    # inicia em background
./04_telemetria.sh status   # estado, PID, amostras e eventos de kernel
./04_telemetria.sh stop     # encerra de forma limpa
```

- A cada 5 segundos grava em CSV: temperatura da GPU e da memória, consumo e limite de energia, uso, memória usada, clocks, motivo de redução de clock, geração e largura do PCIe e erros ECC não corrigidos.
- Métricas não suportadas pelo driver ou pela GPU são descartadas na inicialização. Cada chamada ao `nvidia-smi` tem timeout de 10 segundos.
- Um coletor contínuo do `dmesg` acrescenta cada evento NVRM, Xid, AER e PCIe ao log do kernel, sem sobrescrever.

### Módulo 5 — Benchmark de inferência vLLM

- Executa `vllm bench throughput` com o Llama 3.3 70B Instruct e 1.000 prompts do dataset ShareGPT. O tensor parallel é a quantidade de GPUs, limitada a 1, 2, 4 ou 8 (divisores das 8 cabeças KV do modelo).
- Exige memória somada das GPUs usadas de pelo menos `VLLM_MIN_VRAM_GB` (160 GB): abaixo disso o modelo não carrega, e a etapa fica NÃO EXECUTADO (configuração), não REPROVADO.
- Usa a imagem fixa `vllm/vllm-openai:v0.34.0`, para que os resultados sejam comparáveis entre homologações. A imagem e o digest ficam registrados no resumo.
- Antes de rodar, verifica Docker, runtime NVIDIA, espaço em disco (`VLLM_MIN_HF_GB` no cache do Hugging Face e `VLLM_MIN_DOCKER_GB` no Docker) e acesso ao Docker Hub e ao Hugging Face. Dependência faltando = código `1` com a mensagem `DEPENDENCIA FALTANDO`, que o orquestrador trata como NÃO EXECUTADO.
- O token é lido da variável `HF_TOKEN`; o orquestrador a preenche a partir do `-t`. O modelo fica na constante `VLLM_MODEL`; o orquestrador verifica no início se o token tem acesso a ele.

---

## Solução de problemas

### Falhas de P2P no DCGM (`P2P write verification failed: buffer mismatch`)

Quando muitos pares de GPUs falham no teste `pcie` do DCGM, a causa costuma ser a **plataforma**, não uma GPU com defeito. Em servidores bare-metal, o IOMMU em modo de tradução (comum em AMD EPYC) ou o ACS podem corromper as cópias diretas entre GPUs. O Módulo 1 mostra o modo do IOMMU no relatório e avisa quando ele está em modo de tradução.

1. Confirme o modo do IOMMU:
   ```bash
   cat /proc/cmdline
   sudo dmesg | grep -iE "iommu|AMD-Vi" | head
   nvidia-smi topo -p2p p
   ```
2. Coloque o IOMMU em passthrough (menos invasivo; reversível pelo GRUB): adicione `iommu=pt` ao `GRUB_CMDLINE_LINUX` em `/etc/default/grub`, rode `sudo update-grub` e reinicie.
3. Se não resolver e o servidor **não** usar virtualização com passthrough de GPU (VFIO/SR-IOV), desligue o IOMMU na BIOS e revise as opções de ACS.
4. Valide em poucos minutos, antes de rodar a homologação completa:
   ```bash
   sudo dcgmi diag -r pcie
   ```

Essas são mudanças de configuração no servidor do cliente: combine com ele antes de aplicar.

### Fabric Manager não concluído (`system not yet initialized`, erro 802)

Em servidores com NVSwitch (H100, H200 e B300 SXM), o CUDA só inicializa depois que o Fabric Manager conclui o treinamento do NVLink. O Módulo 1 instala e ativa o Fabric Manager automaticamente. Se o relatório indicar NÃO EXECUTADO por esse motivo, confira:

```bash
nvidia-smi -q | grep -A 2 Fabric
systemctl status nvidia-fabricmanager
journalctl -u nvidia-fabricmanager -b
nv-fabricmanager --version
```

A versão do Fabric Manager precisa ser igual à do driver; a partir do branch 620, ele é lançado separado do driver. No Blackwell, o NVLSM também precisa estar instalado, e ele depende das ferramentas InfiniBand: se o `journalctl` mostrar `ibstat command not found`, faltam `infiniband-diags`/`rdma-core` ou o módulo `ib_umad`. O Módulo 1 instala e carrega esses itens automaticamente; se não conseguir, eles aparecem como FALTANDO na seção DEPENDÊNCIAS do relatório. Correção manual:

```bash
sudo apt-get install -y infiniband-diags rdma-core
sudo modprobe ib_umad
sudo systemctl restart nvidia-fabricmanager
```
 O estado coletado fica em `inventario/fabricmanager.txt`.

### Sistema de pacotes quebrado (`AVISO DE SOFTWARE`)

Com uma instalação pendente ou com erro, todo `apt install` falha, e CUDA, NCCL e Docker não são instalados. O Módulo 1 tenta concluir a instalação e, se o problema for um kernel diferente do que está em uso, remove esse kernel e trava as atualizações dele. Nos demais casos, a causa aparece no aviso e o registro completo fica em `inventario/pacotes_reparo.log`. Para investigar à mão: `sudo dpkg --configure -a` e `dkms status`.

### GPU travada durante o estresse (Xid 119/154, *Recovery Action*)

O relatório identifica a GPU em falha pelo índice, endereço PCI e serial, por exemplo `GPU 1 (PCI 00000000:21:00.0, serial 1324023086915)`. Xid 119 é timeout do GSP (firmware da GPU) e Xid 154 indica que a GPU precisa de reset. As etapas seguintes ficam como **NÃO EXECUTADO** e os travamentos do `nvidia-smi` depois da falha aparecem como **consequência**: não são problemas independentes. A linha do tempo do relatório mostra em que etapa e em que nível do DCGM cada Xid apareceu.

Para separar defeito da GPU de problema da plataforma (slot, riser, BIOS):

1. Reinicie o servidor e confirme que as 8 GPUs voltaram com `nvidia-smi`.
2. Rode `sudo dcgmi diag -r pcie` para validar em poucos minutos.
3. Repita o diagnóstico sem a GPU suspeita, por exemplo `sudo dcgmi diag -r 3 -i 0,2,3,4,5,6,7`.
4. Troque a GPU suspeita de slot com outra: se a falha acompanhar a GPU, é a placa; se ficar no slot, é a plataforma.
5. Colete `sudo nvidia-bug-report.sh` para abrir chamado com o fabricante.
6. Confira se a BIOS e o BMC do servidor estão na versão mais recente do fabricante.

Atualizações de BIOS e trocas de slot no servidor do cliente devem ser combinadas com ele.

---

## Estrutura de diretórios gerada

```
~/homologacao/
├── 01_inventario_log_de_execucao.txt   # Log da preparação e da auditoria de hardware
├── inventario/                         # Hardware, kernel, topologia, PCIe, versões, dependencias.txt, perfil_gpu.txt e nvlink.txt
├── dcgm/                               # JSON de cada nível e log do Módulo 2
├── stress/                             # CSV de telemetria e log do kernel (Módulo 4)
├── benchmark/                          # Saídas e resumos do NCCL e do vLLM, dataset, nccl-tests
├── logs/                               # Log de execução do NCCL, log completo do vLLM e erros das instalações do Módulo 1 (01_instalacoes/)
└── relatorios/                         # Relatório final, pacote .tar.gz, log do orquestrador e registro de baseline
```

---

## Códigos de saída

| Código | Significado |
|---|---|
| `0` | Aprovado |
| `1` | Erro de software ou de execução (teste incompleto) ou dependência faltando. No orquestrador: NÃO EXECUTADO ou INCONCLUSIVO. |
| `2` | GPU caiu do barramento ou travou e ficou pendente de reset (reboot físico obrigatório). Usado pelo Módulo 2 (inclusive no modo `--health`), que identifica a GPU (índice, PCI e serial). |
| `3` | Hardware reprovado |
| `4` | Driver NVIDIA instalado: reboot necessário. Usado pelos Módulos 0 e 1. |

---

## Parâmetros configuráveis

Constantes no início de cada script:

| Constante | Arquivo | Padrão | Descrição |
|---|---|---|---|
| `EXPECTED_GPUS` | 00 (opção `-n`), repassado a 01, 02, 03 e 05 em `HOMOLOG_GPUS` | `8` | Quantidade de GPUs esperada |
| `DCGM_LEVEL` / `DCGM_TRIAGE_LEVEL` | 00 | `4` / `2` | Nível máximo do DCGM e último nível da triagem. Os níveis acima da triagem rodam na etapa de estresse, depois do vLLM; com `DCGM_LEVEL` igual ou menor que a triagem, não há etapa de estresse. |
| `HEALTH_SMI_TIMEOUT` | 02 | `60` | Tempo máximo, em segundos, de cada consulta ao `nvidia-smi` na verificação de saúde |
| `EXPECTED_PCIE_GEN` / `EXPECTED_PCIE_WIDTH` | 01 (`GEN` também em 00) | `5` / `16` | Largura PCIe esperada. A geração esperada vem do máximo informado pela própria GPU; `EXPECTED_PCIE_GEN` só é usado se o driver não informar esse máximo. |
| `DRIVER_PIN` | 01 | vazio | Branch do driver NVIDIA a fixar na instalação automática (vazio = mais recente) |
| `REBOOT_COUNTDOWN` | 00, 01 | `60` | Segundos de aviso antes do reboot após instalar o driver |
| `MIN_CUDA_VERSION` | 01 | `12.8` | CUDA mínimo suportado pelo driver |
| `NVIDIA_CTK_VERSION` | 01 | `1.20.2-1` | Versão do NVIDIA Container Toolkit |
| `MAX_GPU_TEMP_C` | 00 | `90` | Temperatura máxima aceitável no burn-in |
| `LOAD_UTIL_PCT` | 00 | `50` | Uso mínimo para uma amostra contar como "sob carga" |
| `CRITICAL_XIDS` | 00 | ver script | Xids que reprovam o servidor |
| `MIN_BUSBW_GBPS` | 03 | `0` | Banda mínima do NCCL sem P2P (`0` = apenas registra) |
| `P2P_TIMEOUT` | 03 | `600` | Tempo máximo, em segundos, da rodada com P2P |
| `NCCL_TESTS_REF` | 03 | vazio | Commit ou tag do nccl-tests (vazio = ramo principal) |
| `INTERVAL` | 04 | `5` | Intervalo da telemetria, em segundos |
| `VLLM_IMAGE` | 05 | `vllm/vllm-openai:v0.34.0` | Imagem do vLLM |
| `VLLM_MODEL` | 05 | `meta-llama/Llama-3.3-70B-Instruct` | Modelo do benchmark (restrito: a conta do token precisa ter acesso) |
| `FM_WAIT_MAX` | 01 | `600` | Tempo máximo, em segundos, esperando o Fabric Manager concluir o treinamento do NVLink |
| `DCGM_TIMEOUT_L1` … `DCGM_TIMEOUT_L4` | 02 (variável de ambiente) | `1200` / `3600` / `10800` / `21600` | Tempo máximo, em segundos, de cada nível do DCGM |
| `HEALTH_SMI_TIMEOUT` | 02 (variável de ambiente) | `60` | Tempo máximo das consultas do `nvidia-smi` na verificação de saúde |
| `NVSMI_TIMEOUT` / `COLLECT_TIMEOUT` | 01 (variável de ambiente) | `60` / `120` | Tempo máximo, em segundos, de cada chamada do `nvidia-smi` e de cada coleta do inventário (inclui o SEL do BMC). Evita que uma GPU travada pare a homologação |
| `APT_LOCK_WAIT` | 01 | `600` | Tempo máximo, em segundos, esperando uma instalação em andamento liberar o apt |
| `MIN_ROOT_FREE_GB` | 01 | `25` | Espaço livre na raiz abaixo do qual a instalação de pacotes gera aviso |
| `VLLM_MIN_VRAM_GB` | 05 (variável de ambiente) | `160` | Memória somada mínima, em GB, das GPUs usadas pelo vLLM |
| `VLLM_MIN_HF_GB` / `VLLM_MIN_DOCKER_GB` | 05 (variável de ambiente) | `200` / `30` | Espaço livre mínimo, em GB, no cache do Hugging Face e no Docker. Ex.: `sudo VLLM_MIN_HF_GB=160 ./00_homologacao.sh -t <HF_TOKEN>` |
| `DEP_URL_TIMEOUT` | lib (variável de ambiente) | `15` | Tempo máximo, em segundos, de cada teste de acesso a um endereço |

---

## Próximos passos

- Definir `MIN_BUSBW_GBPS` e uma referência de throughput do vLLM a partir de um servidor aprovado.
- Definir a forma de entrega automática do relatório e do pacote de evidências.

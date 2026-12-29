# PadPing

App leve de barra de menu para macOS que acompanha em tempo real a resposta (ms) de controles conectados por Bluetooth, dongle sem fio ou cabo.

## O que mostra
- Tempo médio de resposta (ms) e leituras por segundo direto na barra de menu, com cor de status (verde, amarelo, vermelho)
- Tipo de conexão (Bluetooth, adaptador sem fio ou cabo) e qualidade do sinal Bluetooth
- Porcentagem da bateria com aviso de carga baixa
- Gráfico de estabilidade dos últimos 30 segundos
- Suporte a mais de um controle conectado
- Opção de iniciar junto com o macOS

## Requisitos
- macOS 13 ou superior
- Xcode Command Line Tools (`swiftc`)

## Como compilar e instalar

```bash
chmod +x build.sh
./build.sh --install
```

Depois é só abrir o **PadPing** pelo Spotlight ou na pasta Aplicativos.
